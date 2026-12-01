#!/usr/bin/env python3
"""Live driver: run the real bin/fm-cpu-pass.sh pipeline-start / launch-gate against disposable homes.

Usage: class_reserve_live.py REPO TMP PYTHON TRANSCRIPT
Each case gets its own FM_HOME, pool dir, and sqlite db (tests/fm_cpu_pass_fixture.case); memory facts are
injected only at the native observation boundary (FM_MEMORY_FIXTURE_DIR), the CLI decision code runs unmodified.
"""
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

transcript_path = Path(sys.argv.pop())
sys.path.insert(0, str(Path(sys.argv[1]).resolve() / 'tests'))
from fm_cpu_pass_fixture import *  # noqa: E402,F401,F403
from fm_cpu_pass_fixture import cleanup  # noqa: E402

out = []
results = {}


def log(text):
    out.append(text)
    print(text, flush=True)


def decision_lines(path):
    p = Path(str(path) + '.stderr')
    if not p.exists():
        return []
    return [l for l in p.read_text().splitlines() if 'waiting:' in l or 'unknown' in l or 'overload' in l]


def last_decision(path):
    lines = decision_lines(path)
    return lines[-1].split(' checkout=')[0] if lines else '(no wait line: admitted on first decision)'


def set_reserve(folder, content):
    cfg = folder / 'fmhome' / 'config' / 'pipeline-class-reserve'
    if content is None:
        return cfg
    cfg.parent.mkdir(parents=True, exist_ok=True)
    cfg.write_text(content)
    return cfg


def one_active(folder, db, available):
    change(db, "INSERT INTO runs (id, status, repo_id) VALUES ('active-1', 'running', 'repo')")
    change(db, "INSERT INTO step_results (id, run_id, step_name, step_order, status) VALUES ('a-s', 'active-1', 'review', 1, 'fixing')")
    facts(folder, available=available, runs=[('repo', 'active-1', GIB)])


def start(env, folder, name, priority=None):
    marker = folder / (name + '.ran')
    pri = ['--priority', priority] if priority else []
    return launch(cli + ['pipeline-start'] + pri + ['--', 'touch', str(marker)], env, folder / name), marker


def admitted_now(env, folder, name, priority=None):
    child, marker = start(env, folder, name, priority)
    finish(child)
    text = Path(str(folder / name) + '.stderr').read_text()
    lines = [l for l in text.splitlines() if 'admitted:' in l or 'waiting:' in l]
    return marker.exists(), (lines[-1].split(' checkout=')[0] if lines else '(no decision line)')


def held(env, folder, name, priority=None, needle=None):
    child, marker = start(env, folder, name, priority)
    pending(folder, 1)
    wait_for(lambda: any((needle or 'waiting:') in l for l in decision_lines(folder / name)), name + ' held', child=child)
    return child, marker


def stop(child):
    if child.poll() is None:
        os.killpg(child.pid, signal.SIGTERM)
        finish(child, -signal.SIGTERM)


def scenario(name):
    def wrap(fn):
        log('\n## ' + name)
        try:
            fn()
            results[name] = 'pass'
            log('RESULT: pass')
        except Exception as exc:  # noqa: BLE001
            results[name] = 'FAIL: %s: %s' % (type(exc).__name__, str(exc)[:800])
            log('RESULT: ' + results[name])
        return fn
    return wrap


TIGHT = 16 * GIB - 16384  # one page under projected (9 GiB) + S (8 GiB) == budget (available + 1 GiB held)

try:
    @scenario('S1 slack reserve: fresh other waits one page under the edge; higher classes admit; exact edge admits')
    def _():
        folder, db, env = case('s1', measured=True, available=TIGHT)
        set_reserve(folder, 'slack\n')
        one_active(folder, db, TIGHT)
        child, marker = held(env, folder, 'other', 'other', 'class_reserve=%d' % (8 * GIB))
        log('other (fresh, slack, available=16GiB-1page): ' + last_decision(folder / 'other'))
        assert not marker.exists()
        for hi in ('merge-train', 'machinery', 'vernant-build'):
            ok, line = admitted_now(env, folder, 'hi-' + hi, hi)
            log('%s same state: admitted=%s  %s' % (hi, ok, line))
            assert ok and 'class_reserve' not in line
        assert not marker.exists(), 'other still held after higher classes ran'
        facts(folder, available=16 * GIB, runs=[('repo', 'active-1', GIB)])
        finish(child)
        log('other after +1 page (projected+S == budget): admitted=%s' % marker.exists())
        assert marker.exists()

    @scenario('S2 backward compat: absent file and "0" admit fresh other in the same tight state')
    def _():
        for label, content in (('absent', None), ('config-dir-no-file', 'NODIRFILE'), ('zero', '0\n')):
            folder, db, env = case('s2-' + label, measured=True, available=TIGHT)
            if content == 'NODIRFILE':
                (folder / 'fmhome' / 'config').mkdir(parents=True)
            else:
                set_reserve(folder, content)
            one_active(folder, db, TIGHT)
            ok, line = admitted_now(env, folder, 'other', 'other')
            log('%s: other admitted=%s  %s' % (label, ok, line))
            assert ok and 'class_reserve' not in line

    @scenario('S3 GiB reserve "4": idle-host one-start minimum exempt; holds with one active run; admits when 4 GiB is free')
    def _():
        folder, db, env = case('s3', measured=True, available=11 * GIB)
        set_reserve(folder, '4\n')
        ok, line = admitted_now(env, folder, 'idle', 'other')
        log('idle host, other: admitted=%s  %s' % (ok, line))
        assert ok
        one_active(folder, db, 11 * GIB)
        child, marker = held(env, folder, 'gib', 'other', 'class_reserve=%d' % (4 * GIB))
        log('one active run, available=11GiB: ' + last_decision(folder / 'gib'))
        facts(folder, available=12 * GIB, runs=[('repo', 'active-1', GIB)])
        finish(child)
        log('available=12GiB (9+4 == 13 == budget): admitted=%s' % marker.exists())
        assert marker.exists()

    @scenario('S3b largest 6-digit value "999999" is accepted and holds other even with 40 GiB free')
    def _():
        folder, db, env = case('s3b', measured=True, available=40 * GIB)
        set_reserve(folder, '999999\n')
        one_active(folder, db, 40 * GIB)
        child, marker = held(env, folder, 'big', 'other', 'class_reserve=%d' % (999999 * GIB))
        log('other: ' + last_decision(folder / 'big'))
        ok, line = admitted_now(env, folder, 'hi', 'machinery')
        log('machinery same state: admitted=%s' % ok)
        assert ok and not marker.exists()
        stop(child)

    @scenario('S4 adversarial: interim base rule (before activation) cannot admit fresh other past the reserve')
    def _():
        folder, db, env = case('s4', measured=True, available=20 * GIB, activated=False)
        set_reserve(folder, 'slack\n')
        for run in ('a', 'b'):
            change(db, "INSERT INTO runs (id, status, repo_id) VALUES (?, 'running', 'repo')", (run,))
        facts(folder, available=20 * GIB, runs=[('repo', 'a', 4 * GIB), ('repo', 'b', 4 * GIB)])
        child, marker = held(env, folder, 'other', 'other', 'class_reserve=%d' % (8 * GIB))
        line = last_decision(folder / 'other')
        log('other: ' + line)
        assert 'base_need=%d base_budget=%d' % (17 * GIB, 26 * GIB) in line and 'projected=%d ' % (22 * GIB) in line
        ok, hline = admitted_now(env, folder, 'hi', 'machinery')
        log('machinery same state: admitted=%s' % ok)
        assert ok and not marker.exists()
        stop(child)
        # Control: same state with no reserve admits other through the base rule.
        folder, db, env = case('s4-ctrl', measured=True, available=20 * GIB, activated=False)
        for run in ('a', 'b'):
            change(db, "INSERT INTO runs (id, status, repo_id) VALUES (?, 'running', 'repo')", (run,))
        facts(folder, available=20 * GIB, runs=[('repo', 'a', 4 * GIB), ('repo', 'b', 4 * GIB)])
        ok, line = admitted_now(env, folder, 'other', 'other')
        log('control (no reserve file) other: admitted=%s' % ok)
        assert ok

    @scenario('S5 launch-gate CI-fix resumption is exempt and is served ahead of a reserve-held fresh other')
    def _():
        folder, db, env = case('s5', measured=True, available=TIGHT)
        set_reserve(folder, 'slack\n')
        wt = folder / 'wt-ci'
        wt.mkdir()
        change(db, "INSERT INTO runs (id, status, repo_id) VALUES ('active-1', 'running', 'repo')")
        change(db, "INSERT INTO runs (id, status, repo_id, worktree_dir) VALUES ('ci-resume', 'running', 'repo', ?)", (str(wt),))
        change(db, "INSERT INTO step_results (id, run_id, step_name, step_order, status) VALUES ('a-s', 'active-1', 'review', 1, 'fixing')")
        change(db, "INSERT INTO step_results (id, run_id, step_name, step_order, status) VALUES ('c-s', 'ci-resume', 'ci', 2, 'running')")
        prove(folder, db, 'ci-resume')
        facts(folder, available=TIGHT, runs=[('repo', 'active-1', GIB)])
        child, marker = held(env, folder, 'other', 'other', 'class_reserve=%d' % (8 * GIB))
        log('fresh other queued first: ' + last_decision(folder / 'other'))
        lg_marker = folder / 'lg.ran'
        out_f, err_f = open(folder / 'lg.stdout', 'w'), open(folder / 'lg.stderr', 'w')
        lg = subprocess.Popen(cli + ['launch-gate', '--', 'touch', str(lg_marker)], env=env, stdout=out_f, stderr=err_f,
                              start_new_session=True, cwd=str(wt))
        out_f.close(); err_f.close()
        children.append(lg)
        finish(lg)
        log('launch-gate (run ci-resume, priority other) queued second: admitted=%s; fresh other ran=%s'
            % (lg_marker.exists(), marker.exists()))
        lg_lines = [l.split(' checkout=')[0] for l in (folder / 'lg.stderr').read_text().splitlines() if 'admitted:' in l]
        log('launch-gate decision: ' + (lg_lines[-1] if lg_lines else '(none)'))
        assert lg_marker.exists() and not marker.exists()
        assert lg_lines and 'priority=other' in lg_lines[-1] and 'class_reserve' not in lg_lines[-1], lg_lines
        stop(child)

    @scenario('S6 count fallback (cores=6, limit=2): fresh other capped at 1 slot for slack and for a GiB value; machinery uses the reserved slot')
    def _():
        for value in ('slack', '4'):
            folder, db, env = case('s6-' + value, cores=6, running=1)
            set_reserve(folder, value + '\n')
            child, marker = held(env, folder, 'other', 'other', 'class_reserve=1')
            log('reserve=%s other: %s' % (value, last_decision(folder / 'other')))
            ok, line = admitted_now(env, folder, 'hi', 'machinery')
            log('reserve=%s machinery same state: admitted=%s  %s' % (value, ok, line))
            assert ok and not marker.exists()
            stop(child)
        folder, db, env = case('s6-ctrl', cores=6, running=1)
        ok, line = admitted_now(env, folder, 'other', 'other')
        log('control (no reserve) other: admitted=%s  %s' % (ok, line))
        assert ok

    @scenario('S6b adversarial: count fallback with limit=1 (cores=3) never reserves the only slot')
    def _():
        folder, db, env = case('s6b', cores=3, running=0)
        set_reserve(folder, 'slack\n')
        ok, line = admitted_now(env, folder, 'other', 'other')
        log('other, limit=1, idle: admitted=%s  %s' % (ok, line))
        assert ok and 'class_reserve' not in line

    @scenario('S7 fail closed: malformed, comment, oversize, unreadable, dangling config waits naming the file (even machinery)')
    def _():
        bad = [('word', 'bogus\n'), ('leading-zero', '04\n'), ('negative', '-2\n'), ('plus', '+4\n'),
               ('seven-digits', '1000000\n'), ('decimal', '1.5\n'), ('two-lines', '2\n3\n'),
               ('comment-then-slack', '# reserve one S\nslack\n'), ('slack-inline-comment', 'slack # one S\n'),
               ('SLACK-upper', 'SLACK\n'), ('empty', ''), ('unicode-digit', '٤\n'),
               ('dangling-file', 'LINK'), ('dangling-dir', 'DIRLINK'), ('directory', 'DIR'), ('chmod000', 'CHMOD')]
        for label, content in bad:
            folder, db, env = case('s7-' + label, measured=True, available=40 * GIB)
            cfg = folder / 'fmhome' / 'config' / 'pipeline-class-reserve'
            if content == 'DIRLINK':
                cfg.parent.symlink_to(folder / 'missing-config')
            else:
                cfg.parent.mkdir(parents=True, exist_ok=True)
            if content == 'LINK':
                cfg.symlink_to(folder / 'missing-reserve')
            elif content == 'DIR':
                cfg.mkdir()
            elif content == 'CHMOD':
                cfg.write_text('slack\n'); cfg.chmod(0)
            elif content != 'DIRLINK':
                cfg.write_text(content)
            try:
                child, marker = held(env, folder, 'm', 'machinery', 'class reserve config')
                line = [l for l in decision_lines(folder / 'm') if 'class reserve config' in l][-1]
                assert 'pipeline-class-reserve' in line and not marker.exists(), line
                stop(child)
                i = line.find('pipeline-class-reserve')
                reason = line[i + len('pipeline-class-reserve'):].split(' counted=')[0].split(' priority=')[0]
                log('%-20s machinery held: unknown: class reserve config <case>/fmhome/config/pipeline-class-reserve%s' % (label, reason[:180]))
            finally:
                if content == 'CHMOD':
                    cfg.chmod(0o600)

    @scenario('S7b accepted forms: surrounding whitespace around slack and around a GiB value still parse')
    def _():
        # ws-slack: 9 + 8 > 17 -> held. ws-gib: 9 + 4 <= 17 -> admitted, and the line shows the parsed 4 GiB reserve.
        for label, content, expect, waits in (('ws-slack', '  slack  \n\n', 8 * GIB, True), ('ws-gib', '\t4\n', 4 * GIB, False)):
            folder, db, env = case('s7b-' + label, measured=True, available=TIGHT)
            set_reserve(folder, content)
            one_active(folder, db, TIGHT)
            if waits:
                child, marker = held(env, folder, 'other', 'other', 'class_reserve=%d' % expect)
                log('%s: held: %s' % (label, last_decision(folder / 'other')))
                stop(child)
            else:
                child, marker = start(env, folder, 'other', 'other')
                finish(child)
                text = Path(str(folder / 'other') + '.stderr').read_text()
                log('%s: admitted=%s, parsed class_reserve=%d shown=%s' % (label, marker.exists(), expect,
                                                                         'class_reserve=%d' % expect in text))
                assert marker.exists() and 'class_reserve=%d' % expect in text, text

    @scenario('S8 fail closed: unresolvable root home (garbage secondmate parent) waits naming the reserve file')
    def _():
        folder, db, env = case('s8', measured=True, available=40 * GIB)
        (folder / 'fmhome' / '.fm-secondmate-parent').write_text('garbage\n')
        child, marker = held(env, folder, 'm', 'machinery', 'class reserve config')
        line = [l for l in decision_lines(folder / 'm') if 'class reserve config' in l][-1]
        i = line.find('class reserve config')
        log('machinery held: ...' + line[i:i + 200])
        assert 'root home unresolved' in line and not marker.exists()
        stop(child)
    @scenario('S9 secondmate home: reserve is read from the root (parent) home, not the secondmate FM_HOME')
    def _():
        def secondmate(label, root_cfg, child_cfg):
            folder, db, env = case('s9-' + label, measured=True, available=TIGHT)
            one_active(folder, db, TIGHT)
            (folder / 'fmhome').rename(folder / 'rootfm')
            (folder / 'childfm').mkdir()
            (folder / 'childfm/.fm-secondmate-parent').write_text(
                'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' % (folder / 'rootfm'))
            for home, cfg in (('rootfm', root_cfg), ('childfm', child_cfg)):
                if cfg is not None:
                    (folder / home / 'config').mkdir(parents=True, exist_ok=True)
                    (folder / home / 'config' / 'pipeline-class-reserve').write_text(cfg)
            env['FM_HOME'] = str(folder / 'childfm')
            return folder, db, env
        folder, db, env = secondmate('root-only', 'slack\n', None)
        child, marker = held(env, folder, 'other', 'other', 'class_reserve=%d' % (8 * GIB))
        log('reserve only in root home: other held: ' + last_decision(folder / 'other'))
        stop(child)
        folder, db, env = secondmate('child-only', None, 'slack\n')
        ok, line = admitted_now(env, folder, 'other', 'other')
        log('reserve only in secondmate home: other admitted=%s  %s' % (ok, line))
        assert ok and 'class_reserve' not in line
finally:
    cleanup()
    log('\n## Summary')
    for k, v in results.items():
        log('- %s: %s' % (v.split(':')[0], k))
    transcript_path.write_text('# Class headroom reserve live transcript\n' + '\n'.join(out) + '\n')

sys.exit(0 if all(v == 'pass' for v in results.values()) else 1)
