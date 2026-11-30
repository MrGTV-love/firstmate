#!/usr/bin/env bash
# Recurring status questions through the public collector, presentation and action
# CLI. Clockless and same-clock openings are different work after a resolution;
# unchanged work, real authority holds and live prerequisites keep their receipts.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
test_status_retirement() {
  local tmp
  tmp=$(fm_test_tmproot fm-open-loops-status-retirement)
  python3 - "$ROOT" "$tmp" <<'PY'
import json, os, shutil, stat, subprocess, sys
from pathlib import Path

root, world = map(Path, sys.argv[1:])
code, home, fake = world / 'code', world / 'home', world / 'fakebin'
shutil.copytree(root / 'bin', code)
for path in (fake, *(home / name for name in ('state', 'config', 'data', 'projects', 'user', 'worktree'))):
    path.mkdir(parents=True)
state = home / 'state'
log = 'needs-decision [at=1783814400] [key=choice]: choose rollout order\n'
failures = []
env = {'PATH': f'{fake}:{os.environ["PATH"]}', 'FM_HOME': str(home), 'FM_ROOT_OVERRIDE': str(home),
       'HOME': str(home / 'user'), 'NM_HOME': str(home / 'nm'), 'FM_DURATION_FILE': 'off',
       'FM_CREW_STATE_NO_FORGE': '1', 'FM_OPEN_LOOPS_NOW': '1783821600',
       'GIT_CONFIG_NOSYSTEM': '1', 'GIT_CONFIG_GLOBAL': '/dev/null'}

def script(path, body):
    path.write_text(body)
    path.chmod(0o755)

def run(*args, **options):
    return subprocess.run(args, env=dict(env, **options), cwd=home, timeout=60, check=True,
                          text=True, capture_output=True).stdout.strip()

def observe(label, expected_complete, *, questions=(), evidence='', command=None, **options):
    report = json.loads(run(*(command or (code / 'fm-open-loops.sh', '--json')), **options))
    actual_questions = sorted(r['subject'] for r in report['rows'] if r['category'] == 'unanswered_question')
    coverage = [r['evidence'] for r in report['rows'] if r['subject'] == 'ledger degraded']
    ok = (report['complete'] == expected_complete and len(coverage) == int(not expected_complete)
          and actual_questions == list(questions) and (not evidence or evidence in coverage[0]))
    print(f'{"PASS" if ok else "FAIL"}: {label}: complete={report["complete"]}, '
          f'questions={actual_questions}, degraded={coverage}', flush=True)
    if not ok:
        failures.append(label)

script(fake / 'no-mistakes', '#!/bin/sh\nexit 1\n')
script(fake / 'gh', '#!/bin/sh\nexit 1\n')
snapshot = code / 'fm-fleet-snapshot.sh'
snapshot.rename(code / 'fixture-fleet-snapshot.sh')
script(snapshot, '''#!/usr/bin/env bash
set -e
out=$(bash "${BASH_SOURCE[0]%/*}/fixture-fleet-snapshot.sh" "$@")
if [ -n "${REMOVE_AFTER_LISTING:-}" ] && [ "$1" = --home-input ]; then
  case "$REMOVE_AFTER_LISTING" in closed|closing|live) ;; *) exit 2 ;; esac
  test -f "$FM_HOME/state/$REMOVE_AFTER_LISTING.status"
  rm -- "$FM_HOME/state/$REMOVE_AFTER_LISTING.status"
fi
if [ "${FINISH_CLOSE_AFTER_SNAPSHOT:-}" = 1 ] && [ "$1" = --home-input ]; then
  rm -- "$FM_HOME/state/closing.meta"
  mv -- "$FM_HOME/data/finished-backlog.md" "$FM_HOME/data/backlog.md"
  rm -- "$FM_HOME/state/closing.backlog-close"
fi
printf '%s\\n' "$out"
''')
script(fake / 'perl', '#!/usr/bin/env python3\n' + f'PERL = {shutil.which("perl")!r}\n' + r'''
import os, sys
from pathlib import Path
mode = os.environ.get('STATUS_READ_FAULT')
if mode and sys.argv[-2:-1] == ['--whole-with-identity']:
    path = Path(sys.argv[-6])
    if path.parent == Path(os.environ['FM_HOME']) / 'state':
        if mode == 'remove':
            path.unlink()
        else:
            sys.stderr.write('injected status read error\n')
            sys.exit(1)
os.execv(PERL, [PERL, *sys.argv[1:]])
''')
backlog = home / 'data/backlog.md'
backlog.write_text('## In flight\n- [ ] live - Active (repo: fixture) (kind: ship)\n\n'
                   '## Done\n- [x] closed - Retired (repo: fixture) (kind: ship) (done 2026-07-11)\n')
observe('closed status absent before listing', True)
closed = state / 'closed.status'
closed.write_text(log)
observe('closed status removed after listing', True, REMOVE_AFTER_LISTING='closed')
assert not closed.exists()
live = state / 'live.status'
live.write_text(log)
observe('regular live status supplies its open question', True, questions=['live:choice'])
live.unlink()
observe('live status absent before listing supplies no decision', True)
for task, path in (('closed', closed), ('live', live)):
    path.write_text(log)
    observe(f'{task} status removed at open', task == 'closed',
            evidence='questions live.status' if task == 'live' else '', STATUS_READ_FAULT='remove')
    assert not path.exists()
    path.write_text(log)
    observe(f'{task} status read fails after validation', False,
            evidence=f'questions {path.name}: injected status read error', STATUS_READ_FAULT='error')
    path.chmod(0)
    observe(f'{task} unreadable regular status', False, evidence=f'questions {path.name}')
    path.unlink()
    target = home / 'symlink-target'
    target.write_text(log)
    path.symlink_to(target)
    # A link is absent only for a task whose retirement is recorded.
    observe(f'{task} linked status', task == 'closed', evidence=f'questions {path.name}' if task == 'live' else '')
    target.unlink()
    observe(f'{task} dangling linked status', task == 'closed',
            evidence=f'questions {path.name}' if task == 'live' else '')
    path.unlink()
    path.mkdir()
    observe(f'{task} directory status', False, evidence=f'questions {path.name}')
    path.rmdir()
    os.mkfifo(path)
    observe(f'{task} FIFO status', False, evidence=f'questions {path.name}')
    path.unlink()
    try:
        os.mknod(path, stat.S_IFCHR | 0o600, os.stat('/dev/null').st_rdev)
    except OSError as error:
        # A nonprivileged runner cannot create a device. Substitute only its lstat mode
        # for this one path; still observe the real ledger CLI's coverage output.
        print(f'Device fixture uses injected stat mode: {error.strerror}', flush=True)
        path.touch()
        launch = '''
from pathlib import Path
import os, runpy, stat, sys
entry, target = sys.argv[1:]
real_lstat = Path.lstat
def device_lstat(path):
    info = real_lstat(path)
    return os.stat_result((stat.S_IFCHR | 0o600, *info[1:])) if str(path) == target else info
Path.lstat = device_lstat
sys.argv = [entry, '--json']
runpy.run_path(entry, run_name='__main__')
'''
        command = [sys.executable, '-c', launch, code / 'fm_open_loops.py', path]
    else:
        command = None
    observe(f'{task} device status', False, evidence=f'questions {path.name}', command=command)
    path.unlink()

run('git', 'init', '-q', '-b', 'main', home / 'worktree')
run('git', '-C', home / 'worktree', '-c', 'user.name=fixture', '-c', 'user.email=fixture@example.invalid',
    'commit', '-qm', 'landed baseline', '--allow-empty')
# Emulate the early pane and later endpoint inventory views without a sleep or real pane.
# Only the real crew-state subprocess sees the view in which the retired window still responds.
script(fake / 'tmux', '''#!/bin/sh
case "$1" in
  list-windows)
    printf '%s\\n' fm-live
    [ -z "${FM_CREW_STATE_META_OVERRIDE:-}" ] || printf '%s\\n' fm-closing ;;
  display-message) case "$*" in *pane_current_command*) printf '%s\\n' claude ;; esac ;;
  capture-pane) : ;;
  *) exit 2 ;;
esac
''')
backlog.write_text('## In flight\n- [ ] closing - Retiring (repo: fixture) (kind: ship)\n'
                   '- [ ] live - Active (repo: fixture) (kind: ship)\n\n## Done\n')
for task in ('closing', 'live'):
    (state / f'{task}.meta').write_text(f'kind=ship\nharness=claude\nmode=local-only\n'
                                     f'window=fixture:fm-{task}\nworktree={home / "worktree"}\nspawn_gen=s-new\n')
    gen = run(code / 'fm-busy-event.sh', 'arm', state, task)
    if task == 'live':
        live_gen = gen
        run(code / 'fm-busy-event.sh', 'apply', state, task, 'busy', '--gen', gen,
            '--source', 'claude-hook', '--event', 'user-prompt-submit')
    else:
        run(code / 'fm-busy-event.sh', 'apply', state, task, 'idle', '--gen', gen,
            '--source', 'claude-hook', '--event', 'stop')
(state / 'closing.meta').rename(state / 'closing.meta.parked')
live.write_text(log)
view = next(t for t in json.loads(run(snapshot, '--home-input'))['tasks'] if t['id'] == 'live')
assert view['current_state']['state'] == 'working' and view['endpoint']['agent_alive'] == 'alive', view
print(f'Fixture snapshot before listed-status removal: {view["current_state"]}, {view["endpoint"]}', flush=True)
observe('busy live worker status removed after listing', False,
        evidence='questions live.status', REMOVE_AFTER_LISTING='live')
assert not live.exists()
run(code / 'fm-busy-event.sh', 'apply', state, 'live', 'idle', '--gen', live_gen,
    '--source', 'claude-hook', '--event', 'stop')
(state / 'closing.meta.parked').rename(state / 'closing.meta')
marker = state / 'closing.backlog-close'
run('bash', '-c', '. "$1"; shift; fm_backlog_close_marker_stage "$@"', '_',
    code / 'fm-backlog-transition-lib.sh', marker, 'closing', home / 'data', 's-new', state, '0')
closing = state / 'closing.status'
live.unlink(missing_ok=True)
(state / 'live.meta').rename(state / 'live.meta.parked')
closing.write_text(log)
observe('in-flight closing status removed after listing with matching marker', True,
        REMOVE_AFTER_LISTING='closing')
assert not closing.exists()
closing.write_text(log)
observe('in-flight closing status removed at open with matching marker', True, STATUS_READ_FAULT='remove')
assert not closing.exists()
matching_marker = marker.read_text()
marker.write_text(matching_marker.replace('spawn_gen=s-new', 'spawn_gen=s-old'))
closing.write_text(log)
observe('in-flight status removed with stale marker', False,
        evidence='questions closing.status', REMOVE_AFTER_LISTING='closing')
assert not closing.exists()
marker.write_text(matching_marker)
(state / 'live.meta.parked').rename(state / 'live.meta')
views = {t['id']: t for t in json.loads(run(snapshot, '--home-input'))['tasks']}
for task in ('closing', 'live'):
    view = views[task]
    assert view['current_state']['detail'] == 'no current-state source available', view
    assert view['endpoint']['exists'] == (task == 'live'), view
    assert (state / f'{task}.meta').is_file() and not (state / f'{task}.status').exists()
    print(f'Fixture snapshot: {task}: {view["current_state"]}, {view["endpoint"]}', flush=True)
observe('live worker without current-state source stays degraded', False,
        evidence='worker current state live: no current-state source available')
(state / 'live.meta').unlink()
observe('closing generation without status or endpoint is complete', True)
marker.write_text(marker.read_text().replace('spawn_gen=s-new', 'spawn_gen=s-old'))
observe('stale close marker does not hide an unknown worker', False,
        evidence='worker current state closing: no current-state source available')
closed_backlog = ('## In flight\n\n## Done\n'
                  '- [x] closing - Retired (repo: fixture) (kind: ship) (done 2026-07-11)\n')
in_flight = backlog.read_text()
closing_record = marker.read_text().replace('spawn_gen=s-old', 'spawn_gen=s-new')
marker.unlink()
backlog.write_text(closed_backlog)
observe('closed backlog task without status or endpoint is complete', True)
backlog.write_text(in_flight)
marker.write_text(closing_record)
(backlog.parent / 'finished-backlog.md').write_text(closed_backlog)
observe('close finished after snapshot is not unknown coverage', True, FINISH_CLOSE_AFTER_SNAPSHOT='1')
assert not (state / 'closing.meta').exists() and not marker.exists() and backlog.read_text() == closed_backlog
assert not failures, failures
PY
}
test_status_retirement_record() {
  local tmp
  tmp=$(fm_test_tmproot fm-open-loops-status-retirement-record)
  python3 - "$ROOT" "$tmp" <<'PY'
import json, os, shutil, subprocess, sys
from pathlib import Path

root, world = map(Path, sys.argv[1:])
code, fake = world / 'code', world / 'fakebin'
shutil.copytree(root / 'bin', code)
fake.mkdir()
log = 'needs-decision [at=1783814400] [key=choice]: choose rollout order\n'
failures = []

def script(path, body):
    path.write_text(body)
    path.chmod(0o755)

script(fake / 'no-mistakes', '#!/bin/sh\nexit 1\n')
script(fake / 'gh', '#!/bin/sh\nexit 1\n')
script(fake / 'tmux', '#!/bin/sh\ncase "$1" in list-windows|capture-pane) : ;; *) exit 2 ;; esac\n')
snapshot = code / 'fm-fleet-snapshot.sh'
snapshot.rename(code / 'fixture-fleet-snapshot.sh')
# Teardown's own status retirement (and, for a path that has one, its later record and
# backlog steps) runs between the ledger's state listing and its status read: after the
# fleet snapshot records the task, or, with RETIRE_BEFORE_SNAPSHOT, entirely before it.
script(snapshot, '''#!/usr/bin/env bash
set -e
lib=${BASH_SOURCE[0]%/*}
retire() {
  id=$RETIRE_AFTER_LISTING state=$FM_HOME/state
  test -f "$state/$id.status"
  case "${RETIREMENT:-}" in
    unrecorded|vanish) rm -- "$state/$id.status" ;;
    *) bash -c '. "$1/fm-wake-lib.sh"; . "$1/fm-classify-lib.sh"; status_retire_presentation_task "$2" "$3"' \\
         _ "$lib" "$state" "$id" ;;
  esac
  test ! -e "$state/$id.status"
  case "${RETIREMENT:-}" in
    ''|unrecorded) ;;
    record) rm -- "$state/$id.meta" ;;
    retain) bash -c '. "$1/fm-tasks-axi-lib.sh"; . "$1/fm-backlog-transition-lib.sh"
      fm_backlog_atomic_transition retain "$2/$4.meta" "$2/$4.backlog-close" "$3" "$4" "$2"' \\
        _ "$lib" "$state" "$FM_HOME/data" "$id" ;;
    vanish) rm -- "$state/$id.meta" ;;
    *) exit 2 ;;
  esac
}
retiring=
[ -z "${RETIRE_AFTER_LISTING:-}" ] || [ "$1" != --home-input ] || retiring=1
[ -z "$retiring" ] || [ -z "${RETIRE_BEFORE_SNAPSHOT:-}" ] || retire
out=$(bash "$lib/fixture-fleet-snapshot.sh" "$@")
[ -z "$retiring" ] || [ -n "${RETIRE_BEFORE_SNAPSHOT:-}" ] || retire
printf '%s\\n' "$out"
''')

def call(home, *args, check=True, **options):
    env = {'PATH': f'{fake}:{os.environ["PATH"]}', 'FM_HOME': str(home), 'FM_ROOT_OVERRIDE': str(home),
           'HOME': str(home / 'user'), 'NM_HOME': str(home / 'nm'), 'FM_DURATION_FILE': 'off',
           'FM_CREW_STATE_NO_FORGE': '1', 'FM_OPEN_LOOPS_NOW': '1783821600',
           'GIT_CONFIG_NOSYSTEM': '1', 'GIT_CONFIG_GLOBAL': '/dev/null', **options}
    return subprocess.run(args, env=env, cwd=home, timeout=120, check=check, text=True, capture_output=True)

def fixture_home(name, kind='ship', backlog=True, backend=None):
    home = world / name
    for sub in ('state', 'config', 'data', 'user', 'worktree'):
        (home / sub).mkdir(parents=True)
    if backend:
        (home / 'config/backlog-backend').write_text(backend + '\n')
    if backlog:
        row = '' if kind == 'secondmate' else '- [ ] retiring - Retiring (repo: fixture) (kind: ship)\n'
        (home / 'data/backlog.md').write_text(f'## In flight\n{row}\n## Queued\n\n## Done\n')
    (home / 'state/retiring.meta').write_text(
        f'kind={kind}\nharness=claude\nmode=local-only\nwindow=fixture:fm-retiring\n'
        f'worktree={home / "worktree"}\nhome={home / "worktree"}\nspawn_gen=s-cur\n')
    (home / 'state/retiring.status').write_text(log)
    call(home, 'git', 'init', '-q', '-b', 'main', home / 'worktree')
    call(home, 'git', '-C', home / 'worktree', '-c', 'user.name=fixture', '-c', 'user.email=fixture@example.invalid',
         'commit', '-qm', 'landed baseline', '--allow-empty')
    return home

def gate(home):
    return call(home, 'bash', '-c', '. "$1/fm-tasks-axi-lib.sh"; . "$1/fm-backlog-transition-lib.sh"; '
                'fm_backlog_transition_applies "$2" "$3" "$(sed -n "s/^kind=//p" "$4")"', '_', code,
                home / 'config', home / 'data', home / 'state/retiring.meta', check=False).returncode

def observe(label, home, retained, complete=None, **options):
    report = json.loads(call(home, code / 'fm-open-loops.sh', '--json',
                             RETIRE_AFTER_LISTING='retiring', **options).stdout)
    coverage = [r['evidence'] for r in report['rows'] if r['subject'] == 'ledger degraded']
    named = [e for e in coverage if 'retiring' in e]
    record = home / 'state/retiring.status-retired'
    if retained:
        ok = not named and record.read_text() == 'spawn_gen=s-cur\n' if record.is_file() else False
    else:
        ok = bool(named) and 'questions retiring.status' in named[0]
    ok = ok and complete in (None, report['complete'])
    print(f'{"PASS" if ok else "FAIL"}: {label}: complete={report["complete"]}, degraded={coverage}', flush=True)
    if not ok:
        failures.append(label)

home = fixture_home('secondmate', kind='secondmate')
assert gate(home) == 1
observe('secondmate status retired, then its record removed, between listing and read', home, True,
        RETIREMENT='record')
home = fixture_home('manual', backend='manual')
assert gate(home) == 1
observe('manual-backlog status retired between listing and read', home, True, complete=True)
home = fixture_home('no-backlog', backlog=False)
assert gate(home) == 1
observe('no-markdown-backlog status retired, then its record removed, between listing and read', home, True,
        RETIREMENT='record')
home = fixture_home('retain')
assert gate(home) == 0
call(home, 'bash', '-c', '. "$1"; shift; fm_backlog_close_marker_stage "$@"', '_',
     code / 'fm-backlog-transition-lib.sh', home / 'state/retiring.backlog-close', 'retiring',
     home / 'data', 's-cur', home / 'state', '0', '--retain')
observe('captain-held status retired, then retained to Queued, between listing and read', home, True,
        complete=True, RETIREMENT='retain')
assert not (home / 'state/retiring.meta').exists() and not (home / 'state/retiring.backlog-close').exists()
assert '- [ ] retiring' in (home / 'data/backlog.md').read_text().split('## Queued')[1].split('## Done')[0]
home = fixture_home('stale')
(home / 'state/retiring.status-retired').write_text('spawn_gen=s-old\n')
observe('vanished status of a newer generation than its retirement record degrades', home, False,
        RETIREMENT='unrecorded')
# The whole teardown, record and task record removal included, finishes before the snapshot.
for name, kind, backlog, backend in (('secondmate', 'secondmate', True, None), ('manual', 'ship', True, 'manual'),
                                     ('no-backlog', 'ship', False, None)):
    home = fixture_home(name + '-early', kind=kind, backlog=backlog, backend=backend)
    observe(f'{name} teardown finished before the snapshot', home, True, RETIREMENT='record',
            RETIRE_BEFORE_SNAPSHOT='1')
home = fixture_home('retain-early')
call(home, 'bash', '-c', '. "$1"; shift; fm_backlog_close_marker_stage "$@"', '_',
     code / 'fm-backlog-transition-lib.sh', home / 'state/retiring.backlog-close', 'retiring',
     home / 'data', 's-cur', home / 'state', '0', '--retain')
observe('captain-held retain teardown finished before the snapshot', home, True, complete=True,
        RETIREMENT='retain', RETIRE_BEFORE_SNAPSHOT='1')
home = fixture_home('stale-early')
(home / 'state/retiring.status-retired').write_text('spawn_gen=s-old\n')
observe('newer generation status and task record vanished before the snapshot degrades', home, False,
        RETIREMENT='vanish', RETIRE_BEFORE_SNAPSHOT='1')
assert not failures, failures
PY
}
fm_test_only
fm_test_run_cases test_status_retirement test_status_retirement_record --
TMP_ROOT=$(fm_test_tmproot fm-open-loops-episodes)
python3 - "$ROOT" "$TMP_ROOT" <<'PY'
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

root, world = map(Path, sys.argv[1:])
code = world / 'code'
shutil.copytree(root / 'bin', code / 'bin', ignore=lambda _path, _names: {'fm-fleet-snapshot.sh'})
snapshot = code / 'bin/fm-fleet-snapshot.sh'
snapshot.write_text('#!/usr/bin/env python3\nimport os,pathlib,sys\n'
                    'assert sys.argv[1:] in [["--home-input"],["--contribution-input"]]\n'
                    'sys.stdout.write((pathlib.Path(os.environ["FM_HOME"])/"snapshot.json").read_text())\n')
snapshot.chmod(0o755)
crew = world / 'crew-state'
crew.write_text('#!/usr/bin/env python3\nimport os,pathlib,sys\n'
                'p=pathlib.Path(os.environ["FM_HOME"])/"prerequisite-state"\n'
                'print("state: "+p.read_text().strip()+" · source: pane · synthetic prerequisite")\n')
crew.chmod(0o755)
read_bin = world / 'read-bin'
read_bin.mkdir()
reader = read_bin / 'bash'
reader.write_text('#!/usr/bin/env python3\n' + f'REAL_BASH={shutil.which("bash")!r}\n' + r'''
import json,os,pathlib,subprocess,sys
home=pathlib.Path(os.environ['FM_HOME']).resolve()
trigger=home/'read-change.json'
args=sys.argv[1:]
relevant=(any('status_open_decisions_dated' in arg for arg in args) and args[-1]==str(home/'state/job.status')
          and not os.environ.get('FM_TEST_REPLACE_AT_OPEN'))
change=None
if relevant and trigger.exists():
    change=json.loads(trigger.read_text())
    change['calls']+=1
    path=home/'state/job.status'
    if change['remaining']:
        assert path.is_file() and not path.is_symlink() and path.resolve()==home/'state/job.status'
        change['remaining']-=1
        if change['mode'] in ('before','combined'):
            stage=home/'state/job.status.replacement'
            saved=home/('state/job.status.preserved-'+str(change['calls']))
            assert stage.absolute()==home/'state/job.status.replacement' and not stage.exists() and not saved.exists()
            os.link(path,saved)
            stage.write_text('needs-decision [key=gate]: choose validation action\n')
            assert path.resolve()==home/'state/job.status' and stage.resolve()==home/'state/job.status.replacement'
            os.replace(stage,path)
        if change['mode'] in ('after','combined'):
            change['remove_after_read']=True
    stat=path.stat()
    change['input_stream']=[stat.st_dev,stat.st_ino]
    trigger.write_text(json.dumps(change))
run=subprocess.run([REAL_BASH,*args],capture_output=True)
if change and change.get('remove_after_read'):
    removed=home/'state/job.status.removed-after-read'
    assert path.resolve()==home/'state/job.status' and not removed.exists()
    assert removed.absolute()==home/'state/job.status.removed-after-read'
    path.rename(removed)
sys.stdout.buffer.write(run.stdout);sys.stderr.buffer.write(run.stderr);sys.exit(run.returncode)
''')
reader.chmod(0o755)
opened_reader = read_bin / 'perl'
opened_reader.write_text('#!/usr/bin/env python3\n' + f'REAL_PERL={shutil.which("perl")!r}\n' + r'''
import json,os,pathlib,subprocess,sys
home=pathlib.Path(os.environ['FM_HOME']).resolve()
trigger=home/'read-change.json';path=home/'state/job.status';args=sys.argv[1:]
if os.environ.get('FM_TEST_REPLACE_AT_OPEN') and str(path) in args and trigger.exists():
    change=json.loads(trigger.read_text())
    if change['remaining']:
        assert path.resolve()==home/'state/job.status' and path.is_file() and not path.is_symlink()
        stage=home/'state/job.status.replacement';saved=home/'state/job.status.preserved-at-open'
        assert not stage.exists() and not saved.exists() and stage.absolute()==home/'state/job.status.replacement'
        os.link(path,saved)
        stage.write_text('working: '+('x'*(6000 if change['mode']=='over-cap' else 300))+'\nneeds-decision [key=gate]: choose validation action\n')
        assert path.resolve()==home/'state/job.status' and stage.resolve()==home/'state/job.status.replacement'
        os.replace(stage,path)
        stat=path.stat();change.update(remaining=0,input_stream=[stat.st_dev,stat.st_ino])
        trigger.write_text(json.dumps(change))
run=subprocess.run([REAL_PERL,*args],capture_output=True)
sys.stdout.buffer.write(run.stdout);sys.stderr.buffer.write(run.stderr);sys.exit(run.returncode)
''')
opened_reader.chmod(0o755)
now = 1800000000
iso = lambda value: dt.datetime.fromtimestamp(value, dt.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


class Home:
    def __init__(self, name, opening='stamped', degraded=False):
        self.degraded = degraded
        self.path = world / name
        for directory in ('state', 'data', 'config', 'projects', 'user', 'tmp'):
            (self.path / directory).mkdir(parents=True)
        self.clock = now
        self.env = {key: value for key, value in os.environ.items() if key in ('PATH', 'SYSTEMROOT')}
        self.env.update(HOME=str(self.path / 'user'), TMPDIR=str(self.path / 'tmp'),
                        NM_HOME=str(self.path / 'nm'), FM_HOME=str(self.path), FM_ROOT_OVERRIDE=str(self.path),
                        FM_CREW_STATE_BIN=str(crew), PYTHONDONTWRITEBYTECODE='1',
                        GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/dev/null', FM_DURATION_FILE='off')
        for key, directory in (('STATE', 'state'), ('DATA', 'data'), ('CONFIG', 'config'), ('PROJECTS', 'projects')):
            self.env['FM_' + key + '_OVERRIDE'] = str(self.path / directory)
        self.snapshot = dict(schema='fm-fleet-home-input.v1', tasks=[], backlog=dict(present=True, records=[]))
        self.save_snapshot()
        self.status = self.path / 'state/job.status'
        self.metadata = self.path / 'state/job.meta'
        self.metadata_text = 'kind=scout\nspawn_gen=synthetic-job\n'
        if degraded:
            target = self.path / 'synthetic-meta'
            target.write_text(self.metadata_text)
            self.metadata.symlink_to(target)
        else:
            self.metadata.write_text(self.metadata_text)
        self.open(opening)
        self.collect()
        self.row = self.question()
        assert self.row['overdue'], self.row
        self.present(True)
        if degraded:
            self.route_coverage()

    def call(self, *args, expected=0):
        run = subprocess.run([str(code / 'bin/fm-open-loops.sh'), *map(str, args)],
                             env=dict(self.env, FM_OPEN_LOOPS_NOW=str(self.clock)), cwd=self.path,
                             stdin=subprocess.DEVNULL, text=True, capture_output=True, timeout=60)
        assert run.returncode == expected, (self.path.name, args, run.returncode, run.stdout, run.stderr)
        return run

    def append(self, text):
        with self.status.open('a') as stream:
            stream.write(text + '\n')

    def open(self, stamp):
        tag = f'[at={now - 7200}] ' if stamp == 'stamped' else '[at=unreadable] ' if stamp == 'malformed' else ''
        self.append('needs-decision ' + tag + '[key=gate]: choose validation action')

    def save_snapshot(self):
        (self.path / 'snapshot.json').write_text(json.dumps(self.snapshot))

    def collect(self):
        report = json.loads(self.call('--heartbeat', '--json').stdout)
        assert report['complete'] == (not self.degraded), report
        if self.degraded:
            question = next(row for row in report['rows'] if row['subject'] == 'job:gate')
            assert question['overdue'] and not question.get('stale') and not question.get('informational'), question
            assert question.get('source') is None, 'unsafe full provenance must remain unavailable'
            assert any(row['category'] == 'coverage' and 'must not be a symbolic link' in row['evidence']
                       for row in report['rows']), report
        return report

    def route_coverage(self):
        for row in self.ledger()['rows']:
            if row['category'] == 'coverage':
                self.call('action', row['id'], 'escalated', '--evidence', 'rejected source shape routed for repair')

    def recover_metadata(self):
        preserved = self.path / 'state/job.meta.rejected'
        assert self.metadata.absolute() == self.path / 'state/job.meta'
        assert self.metadata.is_symlink() and self.metadata.resolve() == self.path / 'synthetic-meta'
        assert preserved.absolute() == self.path / 'state/job.meta.rejected' and not preserved.exists()
        self.metadata.rename(preserved)
        self.metadata.write_text(self.metadata_text)
        self.degraded = False
        self.clock += 1
        self.collect()

    def ledger(self):
        return json.loads((self.path / 'state/open-loops.json').read_text())

    def question(self, key='gate'):
        return next(row for row in self.ledger()['rows'] if row['subject'] == 'job:' + key)

    def present(self, needed):
        shown = self.call('--present-overdue')
        assert (self.question()['id'] in shown.stdout) == needed, (self.path.name, needed, shown.stdout)

    def check(self, needed):
        self.call('--check-actions', expected=int(needed))

    def message(self, task='job', name='001.msg', body='follow up', handled=True):
        inbox = self.path / ('state/' + task + '.inbox')
        if handled:
            inbox /= 'handled'
        inbox.mkdir(parents=True, exist_ok=True)
        (inbox / name).write_text('schema=fm-task-inbox.v1\nat=' + iso(self.clock) + '\n--\n' + body + '\n')
        return name

    def act(self, kind='steered'):
        ident = self.question()['id']
        if kind == 'steered':
            args = ('steered', '--evidence', self.message())
        elif kind == 'deferred':
            args = ('deferred', '--evidence', 'bounded wait', '--recheck', iso(now + 7200))
        elif kind == 'bound':
            hold = dict(id='owner-choice', structured=True, state='in_flight', hold_kind='captain',
                        hold_bucket='live', hold_set=iso(now - 7200), since=iso(now - 7200),
                        hold_reason='genuine human choice', requires_child_metadata=False)
            self.snapshot['backlog']['records'] = [hold]
            self.save_snapshot()
            self.collect()
            self.call('--present-overdue')
            captain = next(row for row in self.ledger()['rows'] if row['owner'] == 'captain')
            self.call('action', captain['id'], 'escalated', '--evidence', 'genuine choice remains with owner')
            args = ('escalated', '--evidence', 'decision requested', '--hold', 'owner-choice')
        elif kind == 'waiting':
            self.append(f'needs-decision [at={now - 7200}] [key=prerequisite]: another genuine question')
            self.collect()
            self.call('--present-overdue')
            dependency = self.question('prerequisite')
            self.call('action', dependency['id'], 'escalated', '--evidence', 'prerequisite routed')
            args = ('waiting', '--prerequisite', dependency['id'], '--evidence', 'requires that answer',
                    '--recheck', iso(now + 7200))
        elif kind == 'task-wait':
            (self.path / 'state/helper.meta').write_text('kind=ship\nspawn_gen=synthetic-helper\n')
            (self.path / 'state/helper.status').write_text(f'working [at={now}]: producing prerequisite\n')
            (self.path / 'prerequisite-state').write_text('working\n')
            args = ('waiting', '--prerequisite-task', 'helper', '--evidence',
                    self.message('helper', body='open-loop-row: ' + ident), '--recheck', iso(now + 7200))
        else:
            args = ('escalated', '--evidence', 'question routed')
        self.call('action', ident, *args)
        self.check(False)

    def reopen(self, stamp='unstamped'):
        self.append(f'resolved [at={self.clock}]: [key=gate] earlier gate answered')
        self.open(stamp)
        self.clock += 1801
        self.collect()


# Bind canonical output to the actual read input, including a new stream that
# disappears after reading. Pathname stats cannot distinguish that new opening
# from the legitimate deletion-only control. These assert outcomes, not retries.
for mode in ('combined', 'before', 'whole', 'over-cap', 'unchanged', 'after'):
    home = Home('read-' + mode, 'unstamped')
    home.act()
    original = home.question()['opening']
    home.clock += 1
    home.append('resolved [key=gate]: predecessor answered' if mode in ('before', 'combined', 'whole', 'over-cap')
                else 'working: unrelated progress continues')
    home.env['PATH'] = str(read_bin) + ':' + home.env['PATH']
    if mode in ('whole', 'over-cap'):
        home.env.update(FM_TEST_REPLACE_AT_OPEN='1', FM_STATUS_CAP_BYTES='4096', FM_STATUS_CAP_RESERVE_BYTES='512')
    trigger = home.path / 'read-change.json'
    trigger.write_text(json.dumps(dict(mode=mode, calls=0, remaining=int(mode != 'unchanged'))))
    report = json.loads(home.call('--heartbeat', '--json').stdout)
    observed = home.question()
    change = json.loads(trigger.read_text())
    if mode in ('before', 'combined', 'whole'):
        home.present(True)
        # A live source lost after reading still degrades, without hiding the
        # new opening or allowing the prior receipt to cover it.
        if mode == 'combined':
            assert not report['complete'] and observed.get('source') is None, report
            assert any('question provenance job.status' in row['evidence'] for row in report['rows']), report
            home.route_coverage()
        else:
            assert report['complete'] and observed.get('source'), report
        home.check(True)
        assert observed['opening']['stream'] == change['input_stream']
        assert observed['opening']['stream'] != original['stream']
        print('ok - ' + mode + '-reader stream replacement rejects predecessor receipt using actual input identity', flush=True)
    elif mode == 'over-cap':
        assert not report['complete'] and observed.get('stale') and not observed['overdue'], report
        assert any(row['category'] == 'coverage' and 'read limit' in row['evidence'] for row in report['rows']), report
        home.call('--present-overdue')
        home.check(True)
        print('ok - actual opened whole-file cap is enforced without claiming a clipped prefix complete', flush=True)
    else:
        assert observed['opening'] == original
        if mode == 'after':
            assert not report['complete'] and observed.get('source') is None, report
            assert any('question provenance job.status' in row['evidence'] for row in report['rows']), report
        else:
            assert report['complete'] and observed.get('source'), report
        home.present(False)
        if mode == 'after':
            home.route_coverage()
        home.check(False)
        print('ok - ' + mode + '-reader control preserves the confirmed opening', flush=True)

home = Home('raw-malformed-resolution', 'unstamped')
home.act()
original = home.question()['opening']
with home.status.open('ab') as stream:
    stream.write(b'resol\x00ved [key=gate]: malformed\n')
home.collect()
assert home.question()['opening'] == original
home.present(False)
home.check(False)
print('ok - raw malformed resolution cannot erase a confirmed question or replay its unchanged receipt', flush=True)

# Full task provenance is optional, not the identity of an observed opening.
# Rejected metadata must still refuse waits while ordinary valid receipts cover
# only their own canonical episode. No source or opening identity is fabricated.
for kind in ('steered', 'escalated', 'deferred', 'bound'):
    home = Home('degraded-' + kind, 'unstamped', degraded=True)
    refused = home.call('action', home.row['id'], 'waiting', '--prerequisite-task', 'helper',
                        '--evidence', 'unproved binding', '--recheck', iso(now + 7200), expected=1)
    assert home.row['id'] not in home.ledger()['handling']['actions'], refused.stdout
    home.act(kind)
    home.clock += 1
    home.append('working: unrelated progress continues')
    home.collect()
    home.present(False)
    home.check(False)
    home.reopen()
    assert home.question()['id'] == home.row['id']
    home.present(True)
    home.check(True)
    if kind == 'steered':
        home.message(name='002.msg')
        home.call('action', home.row['id'], 'steered', '--evidence', '002.msg')
        home.check(False)
    else:
        home.act(kind)
    home.recover_metadata()
    assert home.question().get('source'), 'only recovery may restore full provenance'
    home.present(False)
    home.check(False)
    print('ok - degraded ' + kind + ' preserves unchanged work, rejects recurrence and survives source recovery', flush=True)

home = Home('degraded-recovery-without-reopen', 'unstamped', degraded=True)
home.act()
home.recover_metadata()
home.present(False)
home.check(False)
print('ok - metadata-only recovery does not replay an unchanged degraded question', flush=True)

# E1: every supported question receipt form must refer to the surviving opening.
# The same stamped value deliberately appears on both sides of one close/reopen;
# timestamp precision is not event identity. Unstamped input is supported as-is.
for kind in ('steered', 'escalated', 'deferred', 'bound', 'waiting', 'task-wait'):
    for opening, successor in (('stamped', 'unstamped'), ('unstamped', 'unstamped'),
                               ('stamped', 'stamped'), ('stamped', 'malformed')):
        home = Home('reopen-' + kind + '-' + opening + '-' + successor, opening)
        home.act(kind)
        old = home.question()
        home.reopen(successor)
        new = home.question()
        assert old['id'] == new['id'], 'a new episode must not duplicate the durable question row'
        assert new['age_seconds'] is None if successor != 'stamped' else new['age_seconds'] == 9001, new
        home.present(True)
        home.check(True)
        print('ok - new ' + opening + '/' + successor + ' question rejects predecessor ' + kind, flush=True)

# E2: fresh processes, no-op publication and unrelated appends cannot reset a receipt.
for kind in ('steered', 'escalated', 'deferred', 'bound', 'waiting', 'task-wait'):
    home = Home('unchanged-' + kind, 'unstamped')
    home.act(kind)
    original = home.question()['source']
    home.clock += 300
    home.collect()
    home.append('working: unrelated progress continues')
    home.collect()
    assert home.question()['source'] == original
    home.present(False)
    home.check(False)
    print('ok - current unstamped ' + kind + ' survives restart, no-op and unrelated progress', flush=True)

# Delivery is bounded result-follow-up evidence, while existing input-age and
# explicit wait/deferral controls retain their own deadlines.
home = Home('steer-lifetime')
home.act()
home.clock += 5 * 3600
home.collect()
home.present(True)
home.check(True)
assert 'older than four hours' in home.call('action', home.row['id'], 'steered', '--evidence', '001.msg', expected=1).stdout
for kind in ('deferred', 'waiting', 'task-wait'):
    home = Home('expires-' + kind)
    home.act(kind)
    home.clock = now + 7200
    home.present(True)
    home.check(True)
print('ok - expired steering requires result follow-up; delivery input-age and explicit wait/deferral controls remain intact', flush=True)

# Prerequisite truth is rechecked without publication: its end must not be
# hidden by the unchanged source question or the still-future recheck deadline.
for kind, ending in (('waiting', 'resolved'), ('task-wait', 'failed')):
    home = Home('ended-' + ending)
    home.act(kind)
    before = (home.path / 'state/open-loops.json').read_bytes()
    home.clock += 1
    if kind == 'waiting':
        home.append('resolved [key=prerequisite]: answered')
    else:
        (home.path / 'prerequisite-state').write_text('failed\n')
        (home.path / 'state/helper.status').write_text('failed: prerequisite could not be produced\n')
    assert (home.path / 'state/open-loops.json').read_bytes() == before
    home.present(True)
    home.check(True)
    print('ok - ' + ending + ' prerequisite reopens follow-up before recollection', flush=True)

# Ending an actual authority hold restores follow-up, never grants authority.
home = Home('hold-release')
home.act('bound')
home.snapshot['backlog']['records'] = []
home.save_snapshot()
home.present(True)
home.check(True)
print('ok - ended authority hold restores the existing reconciliation path', flush=True)

# Migration: reproduce the historical five-field action digest in an otherwise
# real published ledger, not a fabricated source. Recollection must retain the
# unresolved question but stop accepting that unbound legacy action as current.
home = Home('legacy-status', 'unstamped')
home.act()
ledger = home.ledger()
row = home.question()
fields = [row.get(key) for key in ('category', 'subject', 'owner', 'next_action', 'evidence')]
ledger['handling']['actions'][row['id']]['digest'] = hashlib.sha256(json.dumps(fields).encode()).hexdigest()[:24]
(home.path / 'state/open-loops.json').write_text(json.dumps(ledger))
home.collect()
home.present(True)
home.check(True)
home.clock += 1
home.message(name='002.msg')
home.call('action', row['id'], 'steered', '--evidence', '002.msg')
home.collect()
home.present(False)
home.check(False)
print('ok - a legacy status receipt needs one safe refresh without losing its question', flush=True)

# Preserve the historical captain_hold schema-addition compatibility case.
# These are canonical backlog inputs, not status-origin question identities.
home = Home('legacy-captain-hold')
home.snapshot['backlog']['records'] = [dict(id='choice', structured=True, state='in_flight', hold_kind='captain',
    hold_bucket='live', hold_set=iso(now - 7200), since=iso(now - 7200), hold_reason='genuine human choice',
    requires_child_metadata=False)]
home.save_snapshot()
home.collect()
ledger = home.ledger()
captain = next(row for row in ledger['rows'] if row['owner'] == 'captain')
captain.pop('source')
(home.path / 'state/open-loops.json').write_text(json.dumps(ledger))
home.call('--present-overdue')
home.call('action', captain['id'], 'escalated', '--evidence', 'asked the owner')
home.act()
home.clock += 2 * 86400
home.collect()
home.present(True)
home.check(True)
assert captain['id'] not in home.call('--present-overdue').stdout
assert home.snapshot['backlog']['records'][0]['hold_kind'] == 'captain'
print('ok - unchanged captain_hold survives provenance addition without releasing the hold', flush=True)

home = Home('inapplicable-merged')
refused = home.call('action', home.row['id'], 'merged', '--evidence', 'https://github.com/test/project/pull/1', expected=1)
assert 'merged evidence' in refused.stdout
home.check(True)
print('ok - a merge receipt cannot be fabricated for a status question', flush=True)
PY
