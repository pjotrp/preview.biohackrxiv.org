#!/usr/bin/env python3
"""landlock-exec.py --- restrict a process tree, then exec, with Landlock.

Run as:  landlock-exec.py [--allow-exec DIR]... [--allow-rw DIR]... [--allow-ro DIR]... -- COMMAND ...

Every rule is a path; the wrapper creates a Landlock ruleset, grants

  * EXECUTE  only under the DIRs given with --allow-exec (in practice: the
    container's store items, so nothing written anywhere else can be run --
    not by path, not from a writable dir, not from /gnu/store itself, whose
    directory is writable in a filtered container even though its items are
    read-only mounts);
  * READ     under every allowed DIR;
  * WRITE    only under the DIRs given with --allow-rw;

sets no_new_privs, calls landlock_restrict_self, and execs COMMAND.  Children
inherit the restriction, so a Flask app and everything it spawns are covered.

Why not AppArmor: a profile has to be loaded by root on the host and attached
to the container the daemon starts; Landlock is unprivileged, applied by the
process to itself, and lives in this repository.  Why not noexec alone: noexec
cannot see `python3 /tmp/x.py` (the interpreter is the executable) nor the
memfd+fexecve trick; Landlock cannot see memfd either, so pair this with the
seccomp filter (seccomp-exec.py) for that.

Exit: if Landlock is unavailable the wrapper refuses to exec anything unless
--best-effort is given (a sandbox that silently does nothing is worse than a
service that fails to start).
"""
import ctypes
import os
import stat
import sys

# ---- Landlock -----------------------------------------------------------------
SYS_create_ruleset = 444
SYS_add_rule = 445
SYS_restrict_self = 446

LANDLOCK_CREATE_RULESET_VERSION = 1
LANDLOCK_RULE_PATH_BENEATH = 1

FS_EXECUTE = 1 << 0
FS_WRITE_FILE = 1 << 1
FS_READ_FILE = 1 << 2
FS_READ_DIR = 1 << 3
FS_REMOVE_DIR = 1 << 4
FS_REMOVE_FILE = 1 << 5
FS_MAKE_CHAR = 1 << 6
FS_MAKE_DIR = 1 << 7
FS_MAKE_REG = 1 << 8
FS_MAKE_SOCK = 1 << 9
FS_MAKE_FIFO = 1 << 10
FS_MAKE_BLOCK = 1 << 11
FS_MAKE_SYM = 1 << 12
FS_REFER = 1 << 13          # ABI 2
FS_TRUNCATE = 1 << 14       # ABI 3
FS_IOCTL_DEV = 1 << 15      # ABI 5

PR_SET_NO_NEW_PRIVS = 38

libc = ctypes.CDLL("libc.so.6", use_errno=True)


def _syscall(number, *args):
    ret = libc.syscall(ctypes.c_long(number), *args)
    if ret < 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err))
    return ret


def landlock_abi():
    """The Landlock ABI version, or 0 when Landlock is unavailable."""
    try:
        return _syscall(SYS_create_ruleset, None, ctypes.c_size_t(0),
                        ctypes.c_uint32(LANDLOCK_CREATE_RULESET_VERSION))
    except OSError:
        return 0


def handled_mask(abi):
    """The access rights the ruleset restricts.

    Only the rights this wrapper grants anywhere: EXECUTE, READ, WRITE and the
    few directory operations a service needs in its own workdir.  A wider mask
    (FS_MAKE_*, FS_REFER, FS_IOCTL_DEV ...) makes landlock_add_rule answer
    EINVAL for reasons that are not obvious; handle what you grant, no more.
    """
    mask = FS_EXECUTE | FS_READ_FILE | FS_READ_DIR | FS_WRITE_FILE
    if abi >= 3:
        mask |= FS_TRUNCATE          # writing an existing file
    mask |= FS_MAKE_REG | FS_REMOVE_FILE
    return mask


def restrict(exec_dirs, rw_dirs, ro_dirs):
    abi = landlock_abi()
    if abi < 1:
        return 0
    handled = handled_mask(abi)
    # struct landlock_ruleset_attr { __u64 handled_access_fs; ... }: the kernel
    # accepts the older, shorter form, which is all this needs.
    attr = ctypes.create_string_buffer(bytes(ctypes.c_uint64(handled)))
    ruleset = _syscall(SYS_create_ruleset, attr, ctypes.c_size_t(8),
                       ctypes.c_uint32(0))
    try:
        def add(path, access):
            try:
                fd = os.open(path, os.O_PATH | os.O_CLOEXEC)
            except OSError:
                return
            # READ_DIR is only meaningful for a directory and EXECUTE only for a
            # regular file: granting either for the wrong type makes
            # landlock_add_rule answer EINVAL.  A store entry can be a file
            # (shepherd.conf, a .drv), and *that* was the EINVAL.
            try:
                st = os.fstat(fd)
                if not stat.S_ISDIR(st.st_mode):
                    access &= ~FS_READ_DIR
                if not (stat.S_ISREG(st.st_mode) or stat.S_ISDIR(st.st_mode)):
                    access &= ~FS_EXECUTE
            except OSError:
                pass
            try:
                # struct landlock_path_beneath_attr is *packed*:
                #   __u64 allowed_access; __s32 parent_fd;
                # (12 bytes; with a 32-bit allowed_access the kernel answers
                # EINVAL, which is how this was found.)
                rule = ctypes.create_string_buffer(
                    int(access).to_bytes(8, "little") +
                    int(fd).to_bytes(4, "little", signed=True))
                _syscall(SYS_add_rule, ctypes.c_int(ruleset),
                         ctypes.c_int(LANDLOCK_RULE_PATH_BENEATH),
                         rule, ctypes.c_uint32(0))
            finally:
                os.close(fd)

        # Landlock checks the whole path: a rule on /gnu/store/<item> means
        # nothing unless /, /gnu and /gnu/store are readable, so grant READ on
        # every ancestor.  EXECUTE is *not* granted on the ancestors: /gnu/store
        # is a writable directory in a filtered container, and this is what
        # stops a binary written there from running -- the thing a read-only
        # remount was supposed to do and could not at boot.
        ancestors = set()
        for directory in list(exec_dirs) + list(rw_dirs) + list(ro_dirs):
            parent = os.path.dirname(os.path.abspath(directory))
            while parent and parent != "/":
                ancestors.add(parent)
                parent = os.path.dirname(parent)
        for directory in sorted(ancestors):
            add(directory, FS_READ_FILE | FS_READ_DIR)

        for directory in exec_dirs:
            add(directory, FS_EXECUTE | FS_READ_FILE | FS_READ_DIR)
        for directory in ro_dirs:
            add(directory, FS_READ_FILE | FS_READ_DIR)
        for directory in rw_dirs:
            add(directory, FS_READ_FILE | FS_READ_DIR | FS_WRITE_FILE |
                FS_TRUNCATE | FS_MAKE_REG | FS_REMOVE_FILE)

        if libc.prctl(PR_SET_NO_NEW_PRIVS, ctypes.c_ulong(1),
                      0, 0, 0) != 0:
            raise OSError(ctypes.get_errno(), "prctl(PR_SET_NO_NEW_PRIVS)")
        _syscall(SYS_restrict_self, ctypes.c_int(ruleset), ctypes.c_uint32(0))
    finally:
        os.close(ruleset)
    return abi


def main(argv):
    exec_dirs, rw_dirs, ro_dirs = [], [], []
    best_effort = False
    args = list(argv[1:])
    while args:
        arg = args.pop(0)
        if arg == "--allow-exec":
            exec_dirs.append(args.pop(0))
        elif arg == "--allow-exec-dir":
            # One EXECUTE rule per child of DIR, and none for DIR itself: the
            # store directory is writable in a filtered container, so a binary
            # written *into* it must not run, while its items must.
            base = args.pop(0)
            for child in sorted(os.listdir(base)):
                exec_dirs.append(os.path.join(base, child))
        elif arg == "--allow-rw":
            rw_dirs.append(args.pop(0))
        elif arg == "--allow-ro":
            ro_dirs.append(args.pop(0))
        elif arg == "--best-effort":
            best_effort = True
        elif arg == "--":
            break
        else:
            raise SystemExit("landlock-exec: unknown argument %r" % arg)
    if not args:
        raise SystemExit("landlock-exec: nothing to exec")
    abi = restrict(exec_dirs, rw_dirs, ro_dirs)
    if abi < 1:
        if not best_effort:
            raise SystemExit(
                "landlock-exec: this kernel has no Landlock; refusing to run "
                "unsandboxed (pass --best-effort to override)")
        sys.stderr.write("landlock-exec: no Landlock support; running "
                         "unsandboxed\n")
    os.execvp(args[0], args)


if __name__ == "__main__":
    main(sys.argv)
