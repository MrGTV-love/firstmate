"""A long-lived leftover: holds real resident memory and records any catchable signal it receives."""
import os, signal, sys, time
d, name = sys.argv[1], sys.argv[2]
def got(n, f): open('%s/%s.signalled' % (d, name), 'a').write('%d\n' % n)
for n in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP, signal.SIGQUIT, signal.SIGUSR1, signal.SIGUSR2): signal.signal(n, got)
held = [os.urandom(150 << 20)]
open('%s/%s.ready' % (d, name), 'w').close()
while True:
    if os.path.exists('%s/%s.grow' % (d, name)) and len(held) == 1:
        held.append(os.urandom(600 << 20)); open('%s/%s.grown' % (d, name), 'w').close()
    time.sleep(0.2)
