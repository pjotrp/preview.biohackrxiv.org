# The preview service, as a Guix system container

```
bhxiv-container.scm   the operating-system
container-ssh.scm     sshd on :2224 with the pinned keys, and the banner
shepherd.scm          PID 1 for a container started by the run-guix-container daemon
packages.scm          the application packages as a module; bhxiv-container.scm loads
                      ../guix.scm directly, because a module cannot re-export what a
                      `load' defined after its export list on every Guile
root-container.sh     build it, with a GC root named bhxiv-container
```

## Build and start

```sh
PREVIEW_PORT=9292 ./container/root-container.sh     # -> containers/bhxiv-container
run-guix-container.rb --daemon 127.0.0.1:8989 --fingerprint 74f335bf \
    $(./container/root-container.sh --hash)
ssh -p 2224 -i ~/hello-container-key root@127.0.0.1
```

`--hash` prints the 32-character store hash; the daemon also accepts the root path
but only resolves store items, so the hash is what its client wants.

## What is inside, and what is not

Inside: the application, run out of a **profile** (a profile is what has `GEM_PATH`;
no single package's wrapper can assemble the gem closure), `gen-pdf` through it, git
for cloning a submitted repository, and enough tools to look at a broken container
(`grep`, `procps`, `ssh`).

Not inside: **the database and the ledger**.  Both live on the host under
`$PREVIEW_DATA` (default `/srv/preview`), bind-mounted at `/var/lib/preview`, so a
rebuilt container comes back to the same submissions and the same ledger, and losing
a container is a rebuild rather than a loss.  Secrets and deployment facts are likewise outside: `/etc/preview/env` is bind-mounted
read-only and sourced by the service before it starts:

```
SMTP_HOST SMTP_PORT SMTP_USER SMTP_PASSWORD SMTP_CA SMTP_FROM   # the relay it submits to
EDITOR_EMAIL            # the board the review requests go to
LEDGER_PATH             # the ledger repository it writes and pushes
LEDGER_PUSH=0           # optional: write without pushing (a test instance)
GH_TOKEN                # for that push; the same file, never the repository
PREVIEW_BASE_URL        # the address mailed links should name
```  Without that file the service still
runs; it just cannot send mail or push, which is what a container started only to look
at should do.

## The three places that say which container this is

A store path cannot tell you which container it builds, and neither can a pid:

- `/etc/issue` (the OS's `issue` field) — what a console shows;
- the sshd **Banner** (`/etc/issue.net`), so the name arrives *before* authentication;
- the `container-banner` one-shot shepherd service, whose output is the first line of
  the daemon's log.

All three read one Scheme variable, `%banner`, and the GC root built by
`root-container.sh` carries the same name.

The listening port is part of that: `PREVIEW_PORT` is a **build** parameter, so the
banner names the port the service actually binds — it is exported by the service's
start-up after the env file is read, which means `/etc/preview/env` can carry secrets
but cannot make the banner lie.  A different port means a rebuild, which is cheap and
mostly cached.

## The bind mounts are the fragile part

`guix system container --share=…/--expose=…` bakes the paths into the launcher, and
**drops a path that does not exist at start-up without a word**.  `root-container.sh`
therefore keeps the paths in one place and refuses to build when they are missing —
the alternative is a container that boots and then cannot see its database.

**The paths must exist on the *host*, not merely on the machine you build from.**
This bit cost an hour: when the build runs inside a sandbox whose `/` is a tmpfs, only
the bind-mounted work area (`~/tmp/ai-root` here) is on a real filesystem, and a
`--share` of `/tmp/…` or `/home/…` is dropped silently — the container then comes up
with `/var/lib/preview` as a plain directory on its own overlay, and the service
happily writes the database into the container's ephemeral root.  `root-container.sh`
therefore checks the *filesystem* each path is on and refuses a tmpfs, ramfs or overlay
one, rather than trusting `test -d`.

For production: `/srv/preview` and `/etc/preview` on the host, and nothing inside the
image.
