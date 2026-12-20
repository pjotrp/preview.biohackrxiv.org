#!/bin/sh
# check-no-compiler.sh --- run INSIDE the bhxiv container; exit non-zero if a C
# compiler can be found or the writable areas are executable by path.
#
#   ssh -p 2224 -i ~/hello-container-key root@127.0.0.1 'sh -s' < check-no-compiler.sh
#
# What it asserts, and what it does not:
#
#   * no cc/gcc/clang/ld/as/tcc on PATH, and none by absolute store path;
#   * a C program cannot be compiled;
#   * a binary copied into a writable directory cannot be run by path (noexec).
#
# It does NOT assert that nothing can execute: with ruby and python in the image
# `memfd_create` + `fexecve` runs an ELF from memory, and `noexec` has nothing to
# say about it (measured; see bhxiv-container-plan.md §2b).  That needs seccomp,
# not a mount option.

status=0
fail() { echo "FAIL: $*" >&2; status=1; }
ok()   { echo "ok:   $*"; }

# 1. no compiler on PATH
found=
for t in cc gcc g++ clang clang++ tcc ld ld.bfd ld.gold as; do
	if command -v "$t" >/dev/null 2>&1; then
		fail "$t on PATH: $(command -v "$t")"
		found=yes
	fi
done
[ -z "$found" ] && ok "no compiler on PATH"

# 2. no compiler anywhere in the mounted store.  The -lib outputs are expected:
#    libgcc_s and libstdc++ are what every binary links against.
compilers=$(ls -d /gnu/store/*-gcc-[0-9]*/bin/gcc \
                   /gnu/store/*-g++-[0-9]*/bin/g++ \
                   /gnu/store/*-clang-[0-9]*/bin/clang \
                   /gnu/store/*-tcc-[0-9]*/bin/tcc \
                   /gnu/store/*-binutils-[0-9]*/bin/ld \
                   /gnu/store/*-binutils-[0-9]*/bin/as 2>/dev/null)
if [ -n "$compilers" ]; then
	fail "compiler in the store: $compilers"
else
	ok "no compiler in the mounted store"
fi

# 3. compiling fails
tmp=$(mktemp -d) || exit 1
printf 'int main(void){return 0;}\n' > "$tmp/hello.c"
if ( cd "$tmp" && cc hello.c -o hello ) 2>/dev/null || \
   ( cd "$tmp" && gcc hello.c -o hello ) 2>/dev/null; then
	fail "compiled a C program in $tmp"
else
	ok "cannot compile a C program"
fi

# 4. writable areas are not executable by path
# /proc/mounts, without awk: device mountpoint type options ...
while read -r _dev mnt fstype opts _rest; do
	case $fstype:$opts in
	tmpfs:rw*) case $mnt in /proc*|/sys*|/dev*) continue;; esac ;;
	*) continue ;;
	esac
	# The container's own root is a tmpfs the *runtime* mounts rw and executable;
	# the operating-system definition cannot change its flags.  Report it, do not
	# fail on it: /run, /root and /var/log inherit that, so the honest statement
	# is "no compiler, and the two directories the service writes are not
	# executable", not "nothing anywhere is".
	if [ "$mnt" = "/" ]; then
		echo "note: / is rw+executable (the runtime's tmpfs root): /run, /root,"
		echo "      /var/log inherit it -- a read-only root or seccomp is needed"
		echo "      to close that, see bhxiv-container-plan.md §2b"
		continue
	fi
	probe="$mnt/.probe-$$"
	# a real ELF, copied from the store (which is executable)
	src=$(ls /gnu/store/*coreutils*/bin/true 2>/dev/null | head -1)
	[ -n "$src" ] || continue
	if cp "$src" "$probe" 2>/dev/null && chmod 755 "$probe"; then
		if "$probe" >/dev/null 2>&1; then
			fail "$mnt is executable by path (noexec is not in effect)"
		else
			ok "$mnt: a copied binary does not run by path"
		fi
		rm -f "$probe"
	fi
done < /proc/mounts

# 5. /gnu/store: report, do not fail.  The store filter mounts each item
#    read-only *inside* the directory, so the directory itself is on the
#    container's tmpfs and accepts new entries.  Nothing can use that today (no
#    guix command, no /var/guix/db, no daemon), and remounting the directory
#    read-only at boot needs the mount to happen after the per-item mounts; the
#    first attempt at that (a one-shot shepherd job) stopped the container from
#    booting and was reverted -- see bhxiv-container-plan.md.
if mkdir /gnu/store/.probe-$$ 2>/dev/null; then
	echo "note: /gnu/store accepts new entries (items inside are read-only mounts);"
	echo "      harmless while there is no guix command and no store database here"
	rmdir /gnu/store/.probe-$$ 2>/dev/null
else
	ok "/gnu/store refuses new entries"
fi

rm -rf "$tmp"

echo
if [ "$status" -eq 0 ]; then
	echo "no C compiler; writable areas are not executable by path"
	echo "(reminder: memfd_create+fexecve still runs an ELF from memory -- seccomp, not a mount, is the boundary)"
else
	echo "see the FAIL lines above" >&2
fi
exit "$status"
