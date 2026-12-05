#!/usr/bin/env python3
"""Run only the changed F6/F7 cases of tests/fm-cpu-pass-admission.py against its shared fixture. Usage: REPO TMP PYTHON"""
import ast, os, signal, sys
repo = sys.argv[1]
sys.path.insert(0, os.path.join(repo, 'tests'))
ns = {}
exec('from fm_cpu_pass_fixture import *\nfrom fm_cpu_pass_fixture import cleanup', ns)
tree = ast.parse(open(os.path.join(repo, 'tests/fm-cpu-pass-admission.py')).read())
found = {n.name: n for n in ast.walk(tree) if isinstance(n, ast.FunctionDef) and n.name in ('late_grant', 'lock_contention_record')}
exec(compile(ast.Module(body=list(found.values()), type_ignores=[]), 'admission-cases', 'exec'), ns)
try:
    for name in ('late_grant', 'lock_contention_record'):
        ns[name](); print('pass', name, flush=True)
finally:
    ns['cleanup']()
