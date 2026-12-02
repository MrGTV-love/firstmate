import importlib.util, os, sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('fm_duration', sys.argv[1])
module = importlib.util.module_from_spec(spec)
sys.modules['fm_duration'] = module
spec.loader.exec_module(module)
mode = os.environ.get('FM_TEST_NATIVE', '')
asked = module.ps_table
def ps_table(*args, **kwargs):
    with open(os.environ['FM_TEST_PS_CALLS'], 'a') as log:
        log.write('ps\n')
    return asked(*args, **kwargs)
module.ps_table = ps_table
if mode == 'probe':
    rows = module.native_tree_rows(os.getpid())
    print('rows' if rows is not None else 'none', 'loaded' if module.NATIVE_ROWS['module'] is not None else 'unloaded')
    sys.exit(0)
if mode == 'off':
    module.native_tree_rows = lambda pid: None
elif mode == 'loadfail':
    module.PROC_INFO = module.PROC_INFO.with_name('no-such-helper.py')
elif mode in ('unreadable', 'partial'):
    module.native_tree_rows(os.getpid())
    info = module.NATIVE_ROWS['module']
    if mode == 'partial':
        def torn():
            raise OSError('process table read is not a whole number of records')
        info.kinfo_table = torn
    else:
        read, me = info.cpu_ticks, os.getpid()
        def cpu_ticks(pid):
            # The runner's own rows stay readable; a member of the command's tree does not.
            if pid != me:
                raise LookupError(pid)
            return read(pid)
        info.cpu_ticks = cpu_ticks
sys.argv = sys.argv[1:]
sys.exit(module.main())
