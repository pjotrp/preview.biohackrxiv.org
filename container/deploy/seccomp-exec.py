#!/usr/bin/env python3
"""seccomp-exec.py --- an exec allow-list supervisor for a service tree.

    seccomp-exec.py [--allow-first] [--deny-name NAME]... [--allow-name NAME]... -- CMD ...

The child installs a seccomp filter that *notifies* a supervisor about every
`execve`/`execveat` (and refuses `memfd_create` outright, which Landlock cannot
see), hands the notification fd to this process, and execs CMD.  Every later
exec in the tree is checked here: the requested path is read out of the target's
memory, resolved, and allowed only if it is a store item whose basename is not on
the deny list (or, with --allow-name, is on the allow list).

Why: Landlock confines paths but cannot stop an interpreter it must allow from
reading and running a script an intruder wrote into the service's own writable
directory.  An exec allow-list can: the app starts once, and *new* interpreter
launches are refused.  It is per service -- the helpers a service really spawns
(pandoc, git, TeX) have to be named, and genecup spawns none.

Exit status is the command's.  Every decision is logged to stderr, because the
point of a supervisor is to be readable when something is refused.
"""
import ctypes
import errno
import os
import select
import socket
import struct
import sys

# ---- seccomp ------------------------------------------------------------------
SECCOMP_SET_MODE_FILTER = 1
SECCOMP_FILTER_FLAG_NEW_LISTENER = 1 << 3

SECCOMP_RET_ALLOW = 0x7FFF0000
SECCOMP_RET_ERRNO = 0x00050000
SECCOMP_RET_USER_NOTIF = 0x7FC00000

BPF_LD_W_ABS = 0x20
BPF_JEQ_K = 0x15
BPF_JGE_K = 0x35
BPF_RET_K = 0x06

AUDIT_ARCH_X86_64 = 0xC000003E
AUDIT_ARCH_AARCH64 = 0xC00000B7

SYS_execve = {"x86_64": 59, "aarch64": 221}
SYS_execveat = {"x86_64": 322, "aarch64": 281}
SYS_memfd_create = {"x86_64": 319, "aarch64": 279}

PR_SET_NO_NEW_PRIVS = 38

# _IOWR('!', n, struct ...) -- the sizes are arch-independent
SECCOMP_IOCTL_NOTIF_RECV = 0xC0502100
SECCOMP_IOCTL_NOTIF_SEND = 0xC0182101
SECCOMP_NOTIF_SIZE = 0x50
SECCOMP_USER_NOTIF_FLAG_CONTINUE = 1

libc = ctypes.CDLL("libc.so.6", use_errno=True)


def arch():
    machine = os.uname().machine
    if machine in ("x86_64", "amd64"):
        return "x86_64", AUDIT_ARCH_X86_64
    if machine in ("aarch64", "arm64"):
        return "aarch64", AUDIT_ARCH_AARCH64
    raise SystemExit("seccomp-exec: unsupported architecture %r" % machine)


def stmt(code, k):
    return struct.pack("HBBI", code, 0, 0, k)


def jump(code, k, jt, jf):
    return struct.pack("HBBI", code, jt, jf, k)


def build_filter(names):
    """Notify on exec, refuse memfd_create, allow everything else."""
    machine, audit = arch()
    prog = [stmt(BPF_LD_W_ABS, 4),               # seccomp_data.arch
            jump(BPF_JEQ_K, audit, 1, 0),
            stmt(BPF_RET_K, SECCOMP_RET_ALLOW),  # a foreign ABI: not ours
            stmt(BPF_LD_W_ABS, 0)]               # seccomp_data.nr
    for nr, action in ((SYS_execve[machine], SECCOMP_RET_USER_NOTIF),
                       (SYS_execveat[machine], SECCOMP_RET_USER_NOTIF),
                       (SYS_memfd_create[machine],
                        SECCOMP_RET_ERRNO | errno.EPERM)):
        prog.append(jump(BPF_JEQ_K, nr, 0, 1))
        prog.append(stmt(BPF_RET_K, action))
    prog.append(stmt(BPF_RET_K, SECCOMP_RET_ALLOW))
    body = b"".join(prog)
    return body, len(prog)


def notify_fd(names):
    """Install the filter with a listener and return the listener fd."""
    body, count = build_filter(names)
    buf = ctypes.create_string_buffer(body)         # must outlive the call
    # struct sock_fprog { unsigned short len; struct sock_filter *filter; }
    fprog = ctypes.create_string_buffer(
        struct.pack("HxxxxxxQ", count, ctypes.addressof(buf)))
    fd = libc.syscall(ctypes.c_long(317),                # seccomp(2)
                      ctypes.c_uint(SECCOMP_SET_MODE_FILTER),
                      ctypes.c_uint(SECCOMP_FILTER_FLAG_NEW_LISTENER),
                      ctypes.byref(fprog))
    if fd < 0:
        raise OSError(ctypes.get_errno(), "seccomp(SET_MODE_FILTER)")
    return fd


# ---- the supervisor -----------------------------------------------------------
class Request:
    """One seccomp notification: id, pid, syscall number and raw data."""

    def __init__(self, raw):
        self.raw = raw
        self.id, self.pid, self.flags = struct.unpack_from("<QII", raw, 0)
        self.nr, self.arch = struct.unpack_from("<iI", raw, 16)
        self.args = list(struct.unpack_from("<6Q", raw, 32))

    def _read(self, address, size=4096):
        try:
            with open("/proc/%d/mem" % self.pid, "rb") as mem:
                mem.seek(address)
                return mem.read(size)
        except (OSError, OverflowError):
            return b""

    def _string(self, address):
        raw = self._read(address)
        return raw.split(b"\0", 1)[0].decode("utf-8", "replace")

    def path(self):
        """Read the exec path out of the caller's address space."""
        machine, _ = arch()
        address = self.args[0]
        if self.nr == SYS_execveat[machine]:
            # (dirfd, pathname, argv, envp, flags): the path follows the fd.
            address = self.args[1]
        return self._string(address) or None

    def argv(self, limit=4):
        """The first few arguments the caller is passing, as strings.

        This is what separates `python3 /gnu/store/.../genecup` (the service)
        from `python3 /tmp/evil.py` (an intruder): same executable, different
        script.  argv is an array of pointers, so read the array, then each
        string it points at.
        """
        machine, _ = arch()
        argv_ptr = self.args[1] if self.nr == SYS_execve[machine] else self.args[2]
        if not argv_ptr:
            return []
        table = self._read(argv_ptr, 8 * limit)
        pointers = struct.unpack_from("<%dQ" % (len(table) // 8), table) \
            if table else ()
        return [self._string(ptr) for ptr in pointers if ptr]


def respond(listener_fd, notif_id, allow):
    if allow:
        body = struct.pack("<Qqii", notif_id, 0, 0,
                           SECCOMP_USER_NOTIF_FLAG_CONTINUE)
    else:
        body = struct.pack("<Qqii", notif_id, 0, -errno.EPERM, 0)
    buf = ctypes.create_string_buffer(body)
    libc.ioctl(listener_fd, ctypes.c_ulong(SECCOMP_IOCTL_NOTIF_SEND),
               ctypes.byref(buf))


INTERPRETERS = {"python", "python3", "python3.12", "ruby", "perl", "bash",
                "sh", "texlua", "luatex"}

#: Options that make an interpreter take its program from somewhere other than
#: a file we can inspect -- command line, stdin, a module.
CODE_FROM_ARGV = {"-c", "-e", "-E", "-m", "-i", "--", "-", "-"}


def _store_script(args):
    """True when ARGS (the interpreter's arguments) name a script in the store."""
    if not args:
        return False
    script = args[0]
    if script in CODE_FROM_ARGV:
        return False
    return os.path.realpath(script).startswith("/gnu/store/")


def supervise(listener_fd, allow_first, allow_names, deny_names, child_pid,
              store_only=False, allow_paths=frozenset(), audit=False):
    seen = 0
    while True:
        # The listener fd stays readable-blocking after the tree is gone, so the
        # loop has to notice the service's exit itself; otherwise the supervisor
        # hangs with nothing left to supervise.
        try:
            done, _status = os.waitpid(child_pid, os.WNOHANG)
        except ChildProcessError:
            return
        if done == child_pid:
            return
        if not select.select([listener_fd], [], [], 0.2)[0]:
            continue
        buf = ctypes.create_string_buffer(SECCOMP_NOTIF_SIZE)
        rc = libc.ioctl(listener_fd, ctypes.c_ulong(SECCOMP_IOCTL_NOTIF_RECV),
                        ctypes.byref(buf))
        if rc < 0:
            err = ctypes.get_errno()
            if err in (errno.ENOENT, errno.EINTR):
                continue
            if err in (errno.ENOTTY, errno.EINVAL):
                return          # the filter is gone: the tree exited
            sys.stderr.write("seccomp-exec: recv: %s\n" % os.strerror(err))
            return
        req = Request(buf.raw)
        path = req.path() or ""
        base = os.path.basename(path)
        argv = req.argv()
        script = ""
        if len(argv) > 1:
            script = argv[1]
        real = os.path.realpath(path)
        if audit:
            sys.stderr.write("AUDIT exec %s argv=%s\n" % (real, argv[:3]))
            sys.stderr.flush()
        if seen == 0 and allow_first:
            decision = True
            why = "first exec (the service itself)"
        elif allow_paths and (real in allow_paths or path in allow_paths):
            # The allow-list the deployment actually wants: these exact
            # programs, and for an interpreter, only with a store script.
            if base in INTERPRETERS and not _store_script(argv[1:]):
                decision = False
                why = "allow-listed interpreter without a store script"
            else:
                decision = True
                why = "on the allow-list"
        elif audit:
            decision = True
            why = "audit (would be refused by an allow-list)"
        elif allow_names and (base in allow_names or path in allow_names):
            # An explicitly named helper wins over the interpreter rule: a
            # service that shells out through backticks passes `sh -c ...`, and
            # the script is the whole point.  What it launches is still checked
            # (an interpreter inside it needs a store script), which is where
            # `python3 /tmp/x.py` is refused.
            decision = True
            why = "named helper"
        elif store_only and not (path.startswith("/gnu/store/")
                                 or os.path.realpath(path).startswith("/gnu/store/")):
            decision = False
            why = "not a store path"
        elif store_only and base in INTERPRETERS and not _store_script(argv[1:]):
            # An interpreter needs a store *script* to run.  Without one it has
            # other ways to be handed code: no argument at all reads the program
            # from stdin (`echo 'code' | python3`), and -c/-e/-m/-i take it on
            # the command line.  Measured: with only the argv[1] check, an
            # allowed shell could do `echo 'print(1)' | python3` and it ran.
            decision = False
            why = ("interpreter without a store script (%s)"
                   % (" ".join(argv[1:3]) or "none"))
            # The residual the noexec mount cannot see: the interpreter is a
            # store program, but the *script* it is being handed is an
            # intruder's, written into a directory the service may read.
            decision = False
            why = "interpreter asked to run a script outside the store: %s" % script
        elif deny_names and base in deny_names:
            decision = False
            why = "denied by name"
        elif store_only:
            decision = True
            why = "store path"
        elif allow_names:
            decision = bool(base in allow_names or path in allow_names)
            why = "allow-list" if decision else "not on the allow-list"
        else:
            decision = False
            why = "no allow-list"
        seen += 1
        sys.stderr.write("seccomp-exec: pid %d exec %r (%s) -> %s\n"
                         % (req.pid, path, why, "allow" if decision else "EPERM"))
        sys.stderr.flush()
        respond(listener_fd, req.id, decision)


# ---- main --------------------------------------------------------------------
def main(argv):
    allow_first = False
    store_only = False
    audit = False
    allow_paths = set()
    allow_names, deny_names = set(), set()
    args = list(argv[1:])
    while args:
        arg = args.pop(0)
        if arg == "--allow-first":
            allow_first = True
        elif arg == "--allow-name":
            allow_names.add(args.pop(0))
        elif arg == "--deny-name":
            deny_names.add(args.pop(0))
        elif arg == "--store-only":
            store_only = True
        elif arg == "--audit":
            # Allow everything, but log every exec with its resolved path: this
            # is how the allow-list gets built from evidence instead of a guess.
            # Run the service through its work, grep "AUDIT" out of the log, and
            # put the paths in --allow-exec-path.
            audit = True
        elif arg == "--allow-exec-path":
            allow_paths.add(args.pop(0))
        elif arg == "--":
            break
        else:
            raise SystemExit("seccomp-exec: unknown argument %r" % arg)
    if not args:
        raise SystemExit("seccomp-exec: nothing to exec")

    parent_sock, child_sock = socket.socketpair()
    pid = os.fork()
    if pid == 0:                                    # child: filter, hand over, exec
        try:
            parent_sock.close()
            if libc.prctl(PR_SET_NO_NEW_PRIVS, ctypes.c_ulong(1), 0, 0, 0) != 0:
                raise OSError(ctypes.get_errno(), "prctl(NO_NEW_PRIVS)")
            fd = notify_fd(None)
            socket.send_fds(child_sock, [b"L"], [fd])
            child_sock.close()
            os.execvp(args[0], args)
        except BaseException as exc:                # noqa: BLE001 - then die
            sys.stderr.write("seccomp-exec: child: %s\n" % exc)
            os._exit(127)

    child_sock.close()
    _, fds, _flags, _addr = socket.recv_fds(parent_sock, 1, 1)
    if not fds:
        raise SystemExit("seccomp-exec: no notification fd from the child")
    listener = fds[0]
    parent_sock.close()
    try:
        supervise(listener, allow_first, allow_names, deny_names, pid,
                  store_only=store_only, allow_paths=allow_paths, audit=audit)
    finally:
        try:
            os.waitpid(pid, 0)
        except ChildProcessError:
            pass
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
