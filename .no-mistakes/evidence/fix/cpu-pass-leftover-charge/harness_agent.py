"""Disposable stand-in for the agent the real launch gate starts (and the processes it leaves behind)."""
import fcntl, os, pty, signal, subprocess, sys, termios, time
mode, ctl, name = sys.argv[1], sys.argv[2], sys.argv[3]
def path(s): return os.path.join(ctl, name + s)
def note(s, v):
    with open(path(s) + '.tmp', 'w') as f: f.write(str(v))
    os.replace(path(s) + '.tmp', path(s))
def watch_signals(tag):
    for n in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP, signal.SIGQUIT, signal.SIGUSR1, signal.SIGCONT):
        signal.signal(n, lambda num, _: open(path('.signalled'), 'a').write('%s got %d\n' % (tag, num)))
def daemon(body):
    """double fork + setsid: an orphan of the attempt, parent launchd, cwd = the run worktree."""
    child = os.fork()
    if child:
        os.waitpid(child, 0); return
    os.setsid()
    if os.fork(): os._exit(0)
    null = os.open('/dev/null', os.O_RDWR)
    for fd in (0, 1, 2): os.dup2(null, fd)
    os.closerange(3, 256)
    body(); os._exit(0)
def holder(tag='.orphan', mb=120):
    def body():
        watch_signals('orphan')
        held = [os.urandom(1 << 20) for _ in range(mb)]
        note(tag, os.getpid())
        while not os.path.exists(path('.release-orphan')):
            if os.path.exists(path('.grow')) and not os.path.exists(path('.grown')):
                held += [os.urandom(1 << 20) for _ in range(600)]; note('.grown', 1)
            time.sleep(0.05)
    return body
def fill_and_exit_shell(slave):
    """Make this process a shell that exits while its terminal output is undrained: Darwin leaves it mid-exit."""
    fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
    os.set_blocking(slave, False)
    try:
        while True: os.write(slave, b'x' * 512)
    except OSError: pass
    os.set_blocking(slave, True)
    for fd in (0, 1, 2): os.dup2(slave, fd)
    os.execv('/bin/sh', ['sh', '-c', 'exit 0'])
def stuck_shell_orphan():
    def body():
        watch_signals('tty-holder')
        master, slave = pty.openpty()
        shell = os.fork()
        if shell == 0:
            os.close(master); os.setsid(); fill_and_exit_shell(slave)
        os.close(slave)
        note('.stuck', shell); note('.ttyholder', os.getpid())
        while not os.path.exists(path('.release-orphan')): time.sleep(0.05)
        os.close(master); os.waitpid(shell, 0)
    return body
def wait_release():
    watch_signals('agent')
    note('.agent', os.getpid())
    while not os.path.exists(path('.release-agent')): time.sleep(0.05)

if mode == 'leftover':          # agent leaves an orphan and exits
    daemon(holder()); 
    while not os.path.exists(path('.orphan')): time.sleep(0.02)
elif mode == 'live':            # agent stays alive, with an orphan
    daemon(holder()); wait_release()
elif mode == 'live-stuckshell': # agent stays alive; an orphaned shell below it is stuck mid-exit
    daemon(stuck_shell_orphan()); wait_release()
elif mode == 'live-rootorphan': # agent stays alive; an orphan whose task memory this user cannot read
    top = subprocess.Popen(['/bin/sh', '-c', 'cd / ; /usr/bin/top -l 40 -s 3 -n 1 >/dev/null 2>&1 & echo $!'], stdout=subprocess.PIPE, start_new_session=True)
    note('.top', top.communicate()[0].decode().strip()); wait_release()
elif mode.startswith('rootstuck'):  # the gate's own agent process becomes the shell stuck mid-exit
    if mode == 'rootstuck-child':
        child = os.fork()
        if child == 0:
            null = os.open('/dev/null', os.O_RDWR)
            for fd in (0, 1, 2): os.dup2(null, fd)
            os.setsid(); holder('.orphan', 20)(); os._exit(0)
        while not os.path.exists(path('.orphan')): time.sleep(0.02)
    os.setsid()
    slave = os.open(open(path('.tty')).read(), os.O_RDWR | os.O_NOCTTY)
    note('.agent', os.getpid())
    fill_and_exit_shell(slave)
