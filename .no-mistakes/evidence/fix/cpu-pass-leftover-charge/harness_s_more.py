import sys, subprocess, time, re
from world import *
def dead_pid():
    d = subprocess.Popen(['/usr/bin/true']); d.wait(); return d.pid
def stuck_shell():
    print('\nS3 live agent + an orphaned shell stuck mid-exit (real Darwin process, terminal output never drained):')
    w = World('stuckshell')
    try:
        w.launch('x', 'live-stuckshell'); s = w.pid('x', '.stuck'); h = w.pid('x', '.ttyholder'); time.sleep(2)
        print(w.ps([h, s])); before = w.identity([h, s]); assert 'E' in w.ps([s]).split()[2], 'shell is not mid-exit'
        b, bt = w.start('base', 'a'); assert not b and ('process %d could be run x' % s) in bt, bt
        t, tt = w.start('target', 'a', 30); assert t
        ok, line = w.projection(); assert ok and 'x:launched' in line, line
        print(w.ps([h, s])); same = w.identity([h, s]) == before and 'E' in w.ps([s]).split()[2]
        print('      stuck shell still present, still mid-exit, same start; signals logged:', same, [p.name for p in (w.d / 'ctl').glob('*.signalled')])
        assert same and not list((w.d / 'ctl').glob('*.signalled'))
    finally: w.cleanup()
def stuck_root(mode):
    print('\nS4 (%s) the attempt\'s own agent is a shell stuck mid-exit%s:' % (mode, ', with a child it left running' if 'child' in mode else ' and nothing else is left'))
    w = World(mode)
    try:
        w.launch('x', mode); a = w.pid('x', '.agent'); time.sleep(2)
        kids = [w.pid('x', '.orphan')] if 'child' in mode else []
        print(w.ps([a] + kids)); assert 'E' in w.ps([a]).split()[2]; before = w.identity([a] + kids)
        w.sql("UPDATE runs SET status='completed' WHERE id='x'"); w.run('peer', pid=dead_pid())
        X = int(available()[0] * 0.65); w.measure(X, X); print('      recorded R=S=A=%.1f GiB' % (X / GIB))
        b, bt = w.start('base', 'a'); assert not b
        ok, line = w.projection(BASE); assert not ok and 'x:launched' in line
        t, tt = w.start('target', 'a', 30); assert t
        ok, line = w.projection(); assert ok and 'x:' not in line.split('reserved=')[1], line
        w.show_records(); r = w.records().get('x')
        if kids: assert r['ended_us'] is None and kids[0] in [m[0] for m in r['members']]
        else:
            seen = set()
            def ended():
                q = w.records().get('x'); return q is None or q['ended_us'] is not None
            for i in range(120):
                if ended(): break
                why = subprocess.run([sys.executable, '-B', str(LIB / 'why.py'), str(TARGET), str(w.d / 'pool')], capture_output=True, text=True).stdout.split('\n')[0]
                if why and why[:120] not in seen and len(seen) < 3: seen.add(why[:120]); print('      still held by unrelated host process:', why[:230])
                time.sleep(1); w.decision()
            assert ended()
            print('      record of x:', 'ended and removed' if 'x' not in w.records() else 'ended', '- while its agent is still listed mid-exit:'); print(w.ps([a]))
        assert w.identity([a] + kids) == before and not list((w.d / 'ctl').glob('*.signalled'))
        print('      processes untouched (same pid+start, no signals)')
        w.cleanup(); print('      terminal drained -> the real launch gate exits with status', w.gates['x'].returncode)
    finally: w.cleanup()
def growth():
    print('\nS5 counted run whose agent exited; its leftover grows by 600 MiB between decisions:')
    w = World('growth')
    try:
        w.launch('x', 'leftover'); p = w.pid('x', '.orphan'); w.measure(0.5 * GIB, GIB // 64)
        got = []
        for step in ('before', 'after'):
            ok, line = w.projection(); m = re.search(r'x:(active|ci-waiting|ci-unproven[^:]*):(\d+)', line); assert ok and m and 'x:launched' not in line, line
            got.append(int(m[2])); print(w.ps([p]))
            if step == 'before': w.file('x', '.grow').touch(); w.wait(w.file('x', '.grown').exists, 'grown')
        print('      charge for x re-measured: %.0f MiB -> %.0f MiB (no reservation of R=512 MiB on top, never x:launched)' % (got[0] / 2**20, got[1] / 2**20))
        assert got[1] - got[0] > 500 * 2**20
    finally: w.cleanup()
def lifecycle():
    print('\nS6 record of a stopped run: held while its leftover lives, ended and removed after it exits:')
    w = World('lifecycle')
    try:
        w.launch('x', 'leftover'); p = w.pid('x', '.orphan'); w.sql("UPDATE runs SET status='completed' WHERE id='x'"); w.run('peer', pid=dead_pid())
        ok, _ = w.start('target', 'a', 30); assert ok; w.show_records(); assert w.records()['x']['ended_us'] is None
        w.file('x', '.release-orphan').touch(); w.wait(lambda: not w.ps([p]), 'exit')
        for i in range(10):
            ok, _ = w.start('target', 'b%d' % i, 30); assert ok
            if 'x' not in w.records(): break
            subprocess.run([sys.executable, '-B', str(LIB / 'why.py'), str(TARGET), str(w.d / 'pool')]); time.sleep(1)
        w.show_records(); print('      record of x removed:', 'x' not in w.records()); assert 'x' not in w.records()
    finally: w.cleanup()
def unreadable_orphan():
    print('\nS7 adversarial: a LIVE agent with an orphan whose task memory this user cannot read (setuid-root top):')
    w = World('unreadable')
    try:
        w.launch('x', 'live-rootorphan'); p = w.pid('x', '.top'); time.sleep(1); print(w.ps([p]))
        t, tt = w.start('target', 'a'); print('      top joined by memory reading?', t)
        if not t: assert 'could be run x' in tt
        w.file('x', '.release-agent').touch(); w.gates['x'].wait(30)
        t2, _ = w.start('target', 'gone', 30); print(w.ps([p])); assert t2
    finally: w.cleanup()
for n in sys.argv[1:]:
    try:
        {'shell': stuck_shell, 'root': lambda: stuck_root('rootstuck'), 'rootchild': lambda: stuck_root('rootstuck-child'), 'growth': growth, 'life': lifecycle, 'unread': unreadable_orphan}[n](); print('RESULT %s PASS' % n)
    except Exception as e:
        import traceback; traceback.print_exc(); print('RESULT %s FAIL' % n)
