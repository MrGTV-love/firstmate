"""Begin exiting while 100 undrained pseudo-terminals each make the kernel wait on close: a real process mid-exit.
The test driver receives and holds the master ends, so no helper process joins this one's lineage."""
import array, fcntl, os, socket, sys, time
d, name = os.environ['LIVE_DIR'], os.environ['LIVE_NAME']
pairs = [os.openpty() for _ in range(int(os.environ.get('LIVE_PTYS', '100')))]
sock = socket.socket(socket.AF_UNIX); sock.connect(d + '/s')
for i in range(0, len(pairs), 20):
    socket.send_fds(sock, [b'm'], [m for m, _ in pairs[i:i + 20]]); sock.recv(1)
sock.close()
for m, s in pairs:
    os.close(m)
    flags = fcntl.fcntl(s, fcntl.F_GETFL)
    fcntl.fcntl(s, fcntl.F_SETFL, flags | os.O_NONBLOCK)
    try:
        while True: os.write(s, b'x' * 256)
    except OSError: pass
    fcntl.fcntl(s, fcntl.F_SETFL, flags)
open('%s/%s.exiting' % (d, name), 'w').write(str(os.getpid()))
os._exit(0)
