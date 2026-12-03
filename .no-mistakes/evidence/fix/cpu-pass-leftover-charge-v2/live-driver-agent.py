"""A disposable stand-in agent behind the real launch gate: starts a worker holding real memory, then waits for release."""
import json, os, socket, subprocess, sys, time
d, name, mode = os.environ['LIVE_DIR'], os.environ['LIVE_NAME'], os.environ['LIVE_MODE']
def put(path, text):
    open(path + '.tmp', 'w').write(text); os.rename(path + '.tmp', path)
if mode in ('worker', 'plain'):
    pid = None
    if mode == 'worker':
        w = subprocess.Popen([sys.executable, d + '/worker.py', d, name], start_new_session=True,
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        pid = w.pid
        while not os.path.exists('%s/%s.ready' % (d, name)): time.sleep(0.05)
    put('%s/%s.agent' % (d, name), json.dumps(dict(agent=os.getpid(), worker=pid)))
    while not os.path.exists('%s/%s.release' % (d, name)): time.sleep(0.1)
elif mode == 'midexit':
    put('%s/%s.agent' % (d, name), json.dumps(dict(agent=os.getpid())))
    while not os.path.exists('%s/%s.release' % (d, name)): time.sleep(0.1)
    exec(open(d + '/stuck.py').read())
