"""Mean CPU cost (this process plus reaped children) of one tree sample from each source."""
import importlib.util
import resource
import subprocess
import sys

spec = importlib.util.spec_from_file_location('fm_duration', sys.argv[1])
m = importlib.util.module_from_spec(spec)
sys.dont_write_bytecode = True
spec.loader.exec_module(m)
child = subprocess.Popen(['/bin/sleep', '30'])


def cpu():
    a = resource.getrusage(resource.RUSAGE_SELF)
    b = resource.getrusage(resource.RUSAGE_CHILDREN)
    return a.ru_utime + a.ru_stime + b.ru_utime + b.ru_stime


try:
    m.native_tree_rows(child.pid)
    sources = (
        ('in-process reader', lambda: m.native_tree_rows(child.pid)),
        ('ps sample', lambda: m.ps_table()),
    )
    for name, fn in sources:
        start = cpu()
        for _ in range(50):
            assert fn() is not None
        print(f'{name}: {(cpu() - start) / 50 * 1000:.2f} ms CPU for each sample')
finally:
    child.terminate()
    child.wait()
