#!/usr/bin/env python3
"""Kernel-held advisory locks for the keeper (docs/watchdog.md owns the contract).

  fm-keeper-lock.py exec FILE [--export-fd NAME] [--close-fd N] [--busy-message TEXT] [--busy-exit N] -- CMD...
      Take FILE's lock without waiting, then replace this process with CMD. The
      lock follows the open file, so it is held until CMD and every process it
      starts have exited or closed it. Busy: print the message, exit N (default 75).
  fm-keeper-lock.py spawn FILE [--close-fd N] -- CMD...
      Take FILE's lock without waiting, start CMD detached holding it, and exit 0
      once it is started; the caller sees the lock taken before it returns.
      --close-fd closes that inherited descriptor in CMD (the caller's own lock).
      Busy: exit 75.
  fm-keeper-lock.py probe FILE
      Exit 0 if nothing holds FILE's lock, 1 if something does. Never signals or waits.
  fm-keeper-lock.py wait FILE SECONDS
      Ask each holder of FILE to finish, then wait up to SECONDS for the lock. A
      holder is the process recorded beside the file, signalled only while its
      recorded start time still matches that process. Exit 0 once taken
      (released on exit), 1 on timeout.
"""
import errno
import fcntl
import os
import signal
import subprocess
import sys
import time

BUSY = 75


def usage():
    sys.stderr.write(__doc__)
    sys.exit(2)


def take(path):
    fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as error:
        os.close(fd)
        if error.errno in (errno.EWOULDBLOCK, errno.EAGAIN, errno.EACCES):
            return None
        raise
    os.set_inheritable(fd, True)
    try:
        os.unlink(path + ".pid")
    except OSError:
        pass
    return fd


def started(pid):
    try:
        out = subprocess.run(["ps", "-o", "lstart=", "-p", str(pid)], capture_output=True, text=True,
                             env={"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "TZ": "UTC", "LC_ALL": "C"}).stdout
    except OSError:
        return ""
    return out.strip()


def record_pid(path):
    tmp = "%s.pid.%d" % (path, os.getpid())
    with open(tmp, "w") as stream:
        stream.write("%d\t%s\n" % (os.getpid(), started(os.getpid())))
    os.replace(tmp, path + ".pid")


def holder(path):
    try:
        with open(path + ".pid") as stream:
            pid, _, when = stream.read().rstrip("\n").partition("\t")
        pid = int(pid)
    except (OSError, ValueError):
        return None
    if when and started(pid) == when:
        return pid, when
    return None


def split(args):
    if "--" not in args:
        usage()
    at = args.index("--")
    return args[:at], args[at + 1:]


def option(opts, name, default=None):
    if name in opts:
        at = opts.index(name)
        if at + 1 >= len(opts):
            usage()
        return opts[at + 1]
    return default


def run_exec(path, opts, command):
    fd = take(path)
    if fd is None:
        message = option(opts, "--busy-message")
        if message:
            print(message)
        sys.exit(int(option(opts, "--busy-exit", BUSY)))
    export = option(opts, "--export-fd")
    if export:
        os.environ[export] = str(fd)
    close = option(opts, "--close-fd")
    if close:
        os.close(int(close))
    record_pid(path)
    os.execvp(command[0], command)


def run_spawn(path, opts, command):
    fd = take(path)
    if fd is None:
        sys.exit(BUSY)
    close = option(opts, "--close-fd")
    ready, publish = os.pipe()
    if os.fork() > 0:
        os.close(fd)
        os.close(publish)
        published = os.read(ready, 1)
        sys.exit(0 if published else 1)
    os.close(ready)
    os.setsid()
    if close:
        os.close(int(close))
    record_pid(path)
    os.write(publish, b"1")
    os.close(publish)
    os.execvp(command[0], command)


def run_wait(path, seconds):
    fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
    deadline = time.monotonic() + seconds
    signalled = set()
    while True:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return 0
        except OSError as error:
            if error.errno not in (errno.EWOULDBLOCK, errno.EAGAIN, errno.EACCES):
                raise
        current = holder(path)
        if current and current not in signalled:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return 0
            except OSError:
                pass
            if holder(path) == current:
                signalled.add(current)
                try:
                    os.kill(current[0], signal.SIGTERM)
                except OSError:
                    pass
        if time.monotonic() >= deadline:
            return 1
        time.sleep(0.2)


def run_probe(path):
    fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        return 1
    return 0


def main(argv):
    if len(argv) < 3:
        usage()
    mode, path = argv[1], argv[2]
    if mode == "probe":
        return run_probe(path)
    if mode == "wait":
        if len(argv) != 4:
            usage()
        return run_wait(path, float(argv[3]))
    opts, command = split(argv[3:])
    if not command:
        usage()
    if mode == "exec":
        run_exec(path, opts, command)
    elif mode == "spawn":
        run_spawn(path, opts, command)
    else:
        usage()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
