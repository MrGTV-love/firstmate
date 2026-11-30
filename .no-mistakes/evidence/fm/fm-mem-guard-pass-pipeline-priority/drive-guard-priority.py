#!/usr/bin/env python3
"""Disposable driver: runs only mem_guard_priority_cases from the HEAD test file against REPO.

Usage: drive-guard-priority.py HEAD_TEST_FILE REPO TMP PYTHON
The real bin/fm-mem-guard.sh and real bin/fm-cpu-pass.py of REPO run over the suite's
isolated fixture state (fixture pool dir, fixture sqlite run DB, fixture memory facts, fake df).
"""
import sys, os, re
test_file = sys.argv.pop(1)
repo = os.path.abspath(sys.argv[1])
sys.path.insert(0, os.path.join(repo, 'tests'))
source = open(test_file).read()
start = source.index('def mem_guard_priority_cases():')
end = source.index('\ntry:\n    mem_guard_priority_cases()')
header = 'import json, os, signal, sys\nfrom fm_cpu_pass_fixture import *\nfrom fm_cpu_pass_fixture import cleanup\n'
namespace = {}
exec(compile(header + source[start:end] + '\n', test_file, 'exec'), namespace)
status = 0
try:
    namespace['mem_guard_priority_cases']()
    print('DRIVER RESULT: all guard priority cases matched the expected head behavior')
except AssertionError as exc:
    print('DRIVER RESULT: mismatched cases:', exc)
    status = 1
finally:
    namespace['cleanup']()
sys.exit(status)
