from lab import *
exec((WT/".nm-lab/s4.py").read_text().split("N = 30")[0].replace("from lab import *",""))
import statistics, inspect
# Disposable in-memory variant (no source edit): escape each native argument once, then split the escaped text.
src = inspect.getsource(m.darwin_process_table)
old = 'args = [shown(part) for word in words_raw for part in (word.split() or [b""])]'
new = 'args = [part for word in words_raw for part in (shown(word.translate(WS)).split() or [""])]'
assert old in src
ns = dict(vars(m), WS=bytes.maketrans(b"\t\n\r\x0b\x0c", b"     ")); exec(src.replace(old, new), ns); variant = ns["darwin_process_table"]
res = {"ps": [], "darwin (as committed)": [], "darwin (escape once per argument, scratch variant)": []}
fns = dict(zip(res, (m.ps_process_table, m.darwin_process_table, variant)))
for i in range(60):
    for k, fn in fns.items():
        c = cpu(); fn(); res[k].append((cpu()-c)*1000)
for k, v in res.items(): print(f"interleaved x60 {k}: median {statistics.median(v):.1f} ms CPU/scan, mean {statistics.mean(v):.1f}")
same = diff = 0
for _ in range(3):
    a, b = m.darwin_process_table(), variant()
    for p in set(a) & set(b): same, diff = same + (a[p] == b[p]), diff + (a[p] != b[p])
print(f"variant vs committed rows: {same} identical, {diff} different (live process churn included)")
