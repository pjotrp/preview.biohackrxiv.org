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

# How the host's data reaches the container: rw shares it (today's shape, state
# survives a rebuild), ro exposes it read-only at /srv/preview-ro, ephemeral
# mounts neither and the service starts empty.  The matching noexec tmpfs for
# /tmp and /var/lib/preview belongs in bhxiv-container.scm (it is not there yet:
# the definition side of this switch was reverted with the service-sandbox
# change, so ro/ephemeral currently only decide the mount, not the mount
# options).
PREVIEW_DATA_MODE=${PREVIEW_DATA_MODE:-rw}
export PREVIEW_DATA_MODE

# Secrets: SMTP_*, GH_TOKEN, LEDGER_PATH, PREVIEW_BASE_URL.  Bind-mounted read-only
# and sourced by the service; never in the store, never in this repository.
PREVIEW_ENV=${PREVIEW_ENV_DIR:-/etc/preview}

# The port is baked in at build time: the banner names it and the service binds it, so
# they cannot drift.  Changing it means rebuilding (cheap, and mostly cached).
export PREVIEW_PORT=${PREVIEW_PORT:-9292}

flags() {
	case $PREVIEW_DATA_MODE in
	rw)
		printf '%s' "--share=$PREVIEW_DATA=/var/lib/preview" ;;
	ro)
		printf '%s' "--expose=$PREVIEW_DATA=/srv/preview-ro" ;;
	ephemeral)
		: ;;
	*)
		echo "root-container.sh: unknown PREVIEW_DATA_MODE=$PREVIEW_DATA_MODE" >&2
		exit 1 ;;
	esac
	# The secrets are read-only in every mode, and optional: a container started
	# only to look at runs without mail and without a ledger.
	if [ -d "$PREVIEW_ENV" ]; then
		printf ' %s' "--expose=$PREVIEW_ENV=/etc/preview"
	fi
}

# A path that exists for *us* is not necessarily a path the daemon can see: when this
# script runs inside a sandbox whose / is a tmpfs, only the bind-mounted work areas are
# on the host's filesystem.  Asking for a filesystem *type* does not settle it (stat -f
# says ext2/ext3 for both here), but the device does: a directory on the same device as
# the sandbox root is inside the sandbox, and a bind mount of a host directory is not.
host_visible() {
	sandbox_dev=$(stat -c %d / 2>/dev/null || echo x)
	path_dev=$(stat -c %d "$1" 2>/dev/null || echo y)
	[ "$sandbox_dev" = "$path_dev" ] || return 0
	echo "root-container.sh: $1 is on the sandbox's own root filesystem" >&2
	echo "  The container daemon runs on the host: it can only mount paths that exist" >&2
	echo "  there, and it drops the others without a word -- the container then writes" >&2
	echo "  its database into its own ephemeral root.  Put the data under a bind-mounted" >&2
	echo "  directory (in this sandbox that is ~/tmp/ai-root)." >&2
	return 1
}

check_paths() {
	status=0
	# In ro/ephemeral mode there is no data mount to get wrong; the environment
	# directory is optional everywhere.
	if [ "$PREVIEW_DATA_MODE" = "ephemeral" ]; then
		set -- "$PREVIEW_ENV"
	else
		set -- "$PREVIEW_DATA" "$PREVIEW_ENV"
	fi
	for path in "$@"; do
		if [ ! -d "$path" ]; then
			if [ "$path" = "$PREVIEW_ENV" ]; then
				echo "root-container.sh: $path does not exist: the container will" >&2
				echo "  run without mail, without a ledger token and without GitHub." >&2
				continue
			fi
			echo "root-container.sh: $path does not exist" >&2
			echo "  Guix would drop the mount without a word, and the container" >&2
			echo "  would boot without its data or its configuration." >&2
			status=1
			continue
		fi
		host_visible "$path" || status=1
	# The daemon may have a private /tmp (PrivateTmp= or a namespace of its own),
	# which no device number reveals: what is /tmp for us is another directory for it.
	case $path in
	/tmp/*)
		echo "root-container.sh: warning: $path is under /tmp" >&2
		echo "  If the daemon has a private /tmp, the mount is dropped silently." >&2
		echo "  Prefer a path on the host's real filesystem (/srv/preview in production)." >&2 ;;
	esac
	done
	[ "$status" -eq 0 ] || exit 1
	if [ "$PREVIEW_DATA_MODE" = "rw" ]; then
		# The service writes these; make sure the host user can have them created.
		mkdir -p "$PREVIEW_DATA/work" "$PREVIEW_DATA/state"
	fi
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

# The two application sources come from this checkout, not from the commits guix.scm pins:
# a deploy script should deploy the tree it sits in.  (guix.scm's %preview-commit exists
# for people who only have that file; without --with-source the container would carry
# whatever that pin says, which is how a container came to be missing every page change
# since.)  xiv-publish is a local-file of the sibling checkout already, so only the
# application needs naming here.
# shellcheck disable=SC2086
PREVIEW_SOURCE=$(cd "$HERE/.." && pwd)
export PREVIEW_SOURCE
# The same checkout, named for the .scm files: (current-filename) is #f for a file Guile
# loaded through the module system, so the repository root is passed rather than guessed.
PREVIEW_ROOT=$PREVIEW_SOURCE
export PREVIEW_ROOT
# The service runs as this uid inside the container, and the same uid owns the
# bind-mounted data on the host -- that is the whole point: one person on both sides.
# What /api/version reports: the commit and the date this image was built from.
PREVIEW_GIT=${PREVIEW_GIT:-$(git -C "$PREVIEW_SOURCE" rev-parse --short HEAD 2>/dev/null || echo unknown)}
PREVIEW_DATE=${PREVIEW_DATE:-$(date +%Y%m%d)}
export PREVIEW_GIT PREVIEW_DATE
BHXIV_UID=${BHXIV_UID:-$(id -u)}
BHXIV_GID=${BHXIV_GID:-$(id -g)}
export BHXIV_UID BHXIV_GID
drv=$(guix system container -d --network -L "$HERE/.." $(flags) \
          "$HERE/$NAME.scm" | tail -1)
case $drv in
/gnu/store/*-run-container.drv) ;;
*)
	echo "root-container.sh: $NAME did not produce a run-container derivation: $drv" >&2
	exit 1 ;;
esac

out=$(guix build "$drv" --cores="$CORE" --root="$ROOTS/$NAME" | tail -1)
printf '%-18s %s (web :%s)\n' "$NAME" "$(basename "$out")" "$PREVIEW_PORT"
echo
echo "start it with:"
echo "  run-guix-container.rb --daemon 127.0.0.1:8989 --fingerprint 74f335bf $ROOTS/$NAME"
echo "then enter it with:"
echo "  ssh -p 2224 -i ~/hello-container-key root@127.0.0.1"
