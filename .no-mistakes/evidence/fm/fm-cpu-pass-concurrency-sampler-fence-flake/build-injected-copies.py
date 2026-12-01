import sys, pathlib
S = pathlib.Path(sys.argv[1])
def sub(text, old, new, name):
    assert text.count(old) == 1, '%s: %r found %d times' % (name, old, text.count(old))
    return text.replace(old, new)
def inject(text, name):
    # test-only fault injection in the sampler script, driven by environment variables
    text = sub(text, "    time.sleep(0.02)\n",
        "    time.sleep(0.02)\n"
        "    if os.environ.get('FMT_STALL') and sighted and samples % 10 == 0: time.sleep(float(os.environ['FMT_STALL']))\n"
        "    if os.environ.get('FMT_ONE_STALL') and sighted and not globals().get('_stalled'):\n"
        "        _stalled = True; time.sleep(float(os.environ['FMT_ONE_STALL']))\n", name)
    text = sub(text, "    for name in os.listdir(alive):\n",
        "    for name in ([] if os.environ.get('FMT_NOLOOK') else os.listdir(alive)):\n", name)
    text = sub(text, "peak_total, peak_group, peak_held, samples, gaps, labels, sighted = 0, {}, 0, 0, [], set(), set()\n",
        "if os.environ.get('FMT_EXIT'): sys.exit(3)\n"
        "time.sleep(float(os.environ.get('FMT_START_DELAY', '0')))\n"
        "peak_total, peak_group, peak_held, samples, gaps, labels, sighted = 0, {}, 0, 0, [], set(), set()\n", name)
    return text
head, base = (S / 'head.py').read_text(), (S / 'base.py').read_text()
(S / 'head-inject.py').write_text(inject(head, 'head'))
(S / 'base-inject.py').write_text(inject(base, 'base'))
(S / 'mutant-lax.py').write_text(sub(head, "case.check(max_ms <= shortest_ms, ", "case.check(True, ", 'lax'))
(S / 'mutant-tight.py').write_text(sub(head, "return None if shortest is None else shortest * 1000", "return None if shortest is None else min(shortest * 1000, 50)", 'tight'))
(S / 'mutant-nopeak.py').write_text(sub(head, "    seen['peak_total'] = max(seen['peak_total'], logged_total)\n", "    pass\n", 'nopeak'))
print('built')
# hung worker: the second and later workers of a run never end their busy loop (environment switch FMT_HANG)
(S / 'head-hang.py').write_text(sub(head, "end = time.process_time() + seconds\n",
    "end = time.process_time() + seconds\n"
    "if os.environ.get('FMT_HANG') and open(os.path.join(alive, 'starts.log')).read().count('\\\\n') > 1: end = float('inf')\n", 'hang'))
