from world import *
av, level = available(); X = int(av * 0.5)
print('host: available=%.1f GiB pressure=%d; recorded R=S=A=%.1f GiB (half of available)' % (av / GIB, level, X / GIB))
w = World('leftover')
try:
    ids = ['left%d' % i for i in range(1, 6)]
    pids = {}
    for r in ids:
        w.launch(r, 'leftover'); pids[r] = w.pid(r, '.orphan')
        w.sql("UPDATE runs SET status='completed' WHERE id=?", (r,))
    dead = subprocess.Popen(['/usr/bin/true']); dead.wait()
    w.run('peer', pid=dead.pid)   # one counted run waiting on remote CI, agentless
    w.measure(X, X)
    before = w.identity(pids.values())
    print('\nS1 five stopped runs, each agent exited leaving a 120 MiB process alive:'); print(w.ps(pids.values()))
    b, bt = w.start('base', 'a'); t, tt = w.start('target', 'a')
    assert not b and t, (b, t)
    bo, bl = w.projection(BASE); to, tl = w.projection()
    assert not bo and to and all(r + ':launched' in bl for r in ids) and not any(r + ':' in tl for r in ids)
    print('\nS1 records stay held while leftovers live:'); w.show_records()
    assert all(w.records()[r]['ended_us'] is None for r in ids)
    after = w.identity(pids.values())
    print('\nS5 nothing reaped or signalled: same pid+start before/after =', before == after and len(after) == 5, '; signals logged =', [p.name for p in (w.d / 'ctl').glob('*.signalled')])
    assert before == after and len(after) == 5 and not list((w.d / 'ctl').glob('*.signalled'))

    print('\nS2 same host plus ONE run whose agent is still alive (it also has an orphan):')
    w.measure(0.5 * GIB, 0.5 * GIB); w.launch('alive', 'live'); a = w.pid('alive', '.agent'); w.pid('alive', '.orphan'); w.measure(X, X)
    ok, text = w.start('target', 'live')
    assert not ok
    ok, line = w.projection(); assert not ok and 'alive:launched' in line and not any(r + ':launched' in line for r in ids), line
    print('   agent exits, its orphan stays:')
    w.file('alive', '.release-agent').touch(); w.gates['alive'].wait(30); w.sql("UPDATE runs SET status='completed' WHERE id='alive'")
    ok, text = w.start('target', 'live-gone'); assert ok, text

    print('\nS6 leftovers exit -> records end and stopped runs\' records are removed:')
    for r in ids + ['alive']: w.file(r, '.release-orphan').touch()
    w.wait(lambda: not w.ps(pids.values()), 'orphans exit')
    w.start('target', 'after'); w.start('target', 'after2')
    w.show_records(); left = [r for r in w.records() if r in ids]
    print('      remaining records of the five stopped runs:', left); assert not left
    print('momentary unjoined processes met while a live attempt/base was judged:', w.unknowns)
    print('RESULT PASS')
finally:
    w.cleanup()
