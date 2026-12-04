"""Replay the engine's own admission() on a REAL memory reading, with and without its process list (direct call, not the CLI)."""
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location('engine', os.path.join(sys.argv[1], 'bin/fm-cpu-pass.py'))
e = importlib.util.module_from_spec(spec); spec.loader.exec_module(e)
guard = e.sibling('fm_mem_guard', 'fm-mem-guard.py')
report = guard.admission_sample()
assert not report['errors'], report['errors']
GIB = 1 << 30
counted = {'a': 'repo', 'b': 'repo'}
steps = {r: (e.CI_STEP, 'fixing', None) for r in counted}
for label, run_pids in (('real reading with its process list', e.census_pids(report)),
                        ('same reading, process list removed', e.census_pids({k: v for k, v in report.items() if k != 'processes'}))):
    fit = e.project(8 * GIB, report['runs'], counted, steps, {}, 6 * GIB, 6 * GIB, GIB, 'a', frozenset('ab'),
                    history={'a': 1, 'b': 1}, run_pids=run_pids)
    print('%s: admit=%s %s' % (label, fit['admit'], ' '.join('%s:%s:%d' % x[:3] for x in fit['entries'])))
