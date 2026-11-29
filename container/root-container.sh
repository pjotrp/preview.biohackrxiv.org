#! /bin/sh
#
# Build the BioHackrXiv preview container, with a GC root named after it.
#
#   ./root-container.sh                    # build (uses /srv/preview and /etc/preview)
#   PREVIEW_DATA=~/data ./root-container.sh
#   ./root-container.sh --list             # what the root points at
#   ./root-container.sh --hash             # just the store hash, for the daemon
#
# Why this script exists rather than a command in a README: the bind mounts are
# part of the *derivation* (`guix system container -d --share=…`), and Guix drops
# an --expose/--share of a path that does not exist **silently**.  A container built
# that way boots, and then cannot see the database it was supposed to keep.  So the
# paths live here, in one place, and are checked before the build rather than after
# the surprise.
#
# The root is named containers/bhxiv-container -- the container's own host-name -- so
# the same word appears in the daemon's --list, in the container's /etc/issue and
# here.  It pins the container against `guix gc`, and the daemon accepts the root
# path where a hash would go.

set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
ROOTS=${CONTAINER_ROOT_DIR:-$HOME/tmp/ai-root/factory/containers}
CORE=${CONTAINER_BUILD_CORES:-8}
NAME=bhxiv-container

# Where the data lives on the *host*.  The container sees it at /var/lib/preview:
# the submissions database, the preview workdir and the ledger clone.  A rebuilt
# container comes back to the same state, which is the whole point of not putting
# the database in the image.
PREVIEW_DATA=${PREVIEW_DATA:-/srv/preview}

# Secrets: SMTP_*, GH_TOKEN, LEDGER_PATH, PREVIEW_BASE_URL.  Bind-mounted read-only
# and sourced by the service; never in the store, never in this repository.
PREVIEW_ENV=${PREVIEW_ENV_DIR:-/etc/preview}

flags() {
	printf '%s' "--share=$PREVIEW_DATA=/var/lib/preview"
	printf ' %s' "--expose=$PREVIEW_ENV=/etc/preview"
}

# A path that exists for *us* is not necessarily a path the daemon can see: when this
# script is run inside a sandbox whose / is a tmpfs, only the bind-mounted work area
# lives on a real filesystem, and a --share of anything else is dropped without a word.
# So check where each path actually is, not just that it is there.
host_visible() {
	fstype=$(findmnt -n -o FSTYPE -T "$1" 2>/dev/null || echo unknown)
	case $fstype in
	tmpfs|ramfs|overlay|unknown)
		echo "root-container.sh: $1 is on a $fstype filesystem" >&2
		echo "  The container daemon runs on the host: it can only mount paths that exist" >&2
		echo "  there.  Put the data under a bind-mounted directory (in this sandbox that is" >&2
		echo "  ~/tmp/ai-root) and point PREVIEW_DATA/PREVIEW_ENV_DIR at it." >&2
		return 1 ;;
	esac
	return 0
}

check_paths() {
	status=0
	for path in "$PREVIEW_DATA" "$PREVIEW_ENV"; do
		if [ ! -d "$path" ]; then
			echo "root-container.sh: $path does not exist" >&2
			echo "  Guix would drop the mount without a word, and the container" >&2
			echo "  would boot without its data or its configuration." >&2
			status=1
			continue
		fi
		host_visible "$path" || status=1
	done
	[ "$status" -eq 0 ] || exit 1
	# The service writes these; make sure the host user can have them created.
	mkdir -p "$PREVIEW_DATA/work" "$PREVIEW_DATA/state"
}

case ${1:-} in
--list)
	printf '%-18s %s\n' "$NAME" "$(readlink -f "$ROOTS/$NAME" 2>/dev/null || echo '(not built)')"
	exit 0 ;;
--hash)
	readlink -f "$ROOTS/$NAME" | sed 's|.*/\([a-z0-9]\{32\}\)-run-container|\1|'
	exit 0 ;;
esac

check_paths

# `guix build --root' refuses to replace an existing root ("failed to create GC
# root: File exists"), so the old link goes first.  A directory there is somebody
# else's mistake, not ours to delete.
mkdir -p "$ROOTS"
if [ -L "$ROOTS/$NAME" ]; then
	rm -f "$ROOTS/$NAME"
elif [ -e "$ROOTS/$NAME" ]; then
	echo "root-container.sh: $ROOTS/$NAME exists and is not a symlink" >&2
	exit 1
fi

# shellcheck disable=SC2086
drv=$(guix system container -d --network -L "$HERE/.." $(flags) \
          "$HERE/$NAME.scm" | tail -1)
case $drv in
/gnu/store/*-run-container.drv) ;;
*)
	echo "root-container.sh: $NAME did not produce a run-container derivation: $drv" >&2
	exit 1 ;;
esac

out=$(guix build "$drv" --cores="$CORE" --root="$ROOTS/$NAME" | tail -1)
printf '%-18s %s\n' "$NAME" "$(basename "$out")"
echo
echo "start it with:"
echo "  run-guix-container.rb --daemon 127.0.0.1:8989 --fingerprint 74f335bf $ROOTS/$NAME"
echo "then enter it with:"
echo "  ssh -p 2224 -i ~/hello-container-key root@127.0.0.1"
