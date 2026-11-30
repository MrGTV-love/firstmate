#!/usr/bin/env python3
"""Disposable driver: real fm-mem-guard.sh + real fm-cpu-pass.py engine over the suite's isolated fixture
(fixture pool dir, fixture sqlite run DB, fixture memory facts, fake df) and a fake no-mistakes client.
For each stated class and for no class, read the engine's own 'pipeline-start admitted' line.
Usage: drive-guard-queue-class.py REPO TMP PYTHON"""
import os, sys, re
sys.path.insert(0, os.path.join(os.path.abspath(sys.argv[1]), 'tests'))
from fm_cpu_pass_fixture import *  # noqa
from fm_cpu_pass_fixture import cleanup
status = 0
try:
    fake_bin = root / 'client'; fake_bin.mkdir()
    (fake_bin / 'no-mistakes').write_text('#!' + python + '\nimport os, pathlib, sqlite3, sys\n'
        "folder = pathlib.Path(os.environ['CASE_FOLDER'])\n"
        "with sqlite3.connect(folder / 'state.sqlite') as db: db.execute(\"INSERT INTO runs (id, status) VALUES (?, 'running')\", (sys.argv[-1],))\n"
        "(folder / 'client-ran').write_text(' '.join(sys.argv[1:]))\n")
    (fake_bin / 'no-mistakes').chmod(0o700)
    fake_df = repo / 'tests/assets/fake-bin'
    for priority in (None, 'machinery', 'merge-train', 'vernant-build', 'other'):
        name = 'q-' + (priority or 'none')
        folder, db, env = case(name, cores=18, running=0)
        env.update(HOME=str(folder), FM_STATE_OVERRIDE=str(folder / 'fmhome/state'), FM_FAKE_DF_AVAIL_KB=str(30 * 1048576),
                   PATH=os.pathsep.join(map(str, (fake_bin, fake_df, env['PATH']))))
        option = [] if priority is None else ['--pipeline-priority', priority]
        command = ['bash', str(repo / 'bin/fm-mem-guard.sh'), 'run'] + option + ['--', 'no-mistakes', 'axi', 'run', '--intent', name]
        result = run_to_exit(command, name, cwd=folder, env=env, capture_output=True, text=True)
        lines = [l for l in result.stderr.splitlines() if 'pipeline-start admitted' in l or 'pipeline-start waiting' in l]
        got = [re.search(r'priority=(\S+)', l).group(1) for l in lines]
        want = priority or 'other'
        ok = result.returncode == 0 and got == [want] and (folder / 'client-ran').exists()
        status |= not ok
        print('$ fm-mem-guard.sh run %s-- no-mistakes axi run --intent %s' % (' '.join(option) + (' ' if option else ''), name))
        print('  exit=%d fake_client_ran=%s engine_lines=%d expected_class=%s -> %s' % (result.returncode, (folder / 'client-ran').exists(), len(lines), want, 'OK' if ok else 'MISMATCH'))
        for l in lines: print('  ' + re.sub(r' checkout=.*', ' ...', l))
finally:
    cleanup()
print('DRIVER RESULT:', 'every class queued as stated; no class queued as other' if not status else 'MISMATCH')
sys.exit(status)
