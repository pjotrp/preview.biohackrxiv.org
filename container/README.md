# The preview service, as a Guix system container

```
bhxiv-container.scm   the operating-system
container-ssh.scm     sshd on :2224 with the pinned keys, and the banner
shepherd.scm          PID 1 for a container started by the run-guix-container daemon
packages.scm          the application packages, loaded from ../guix.scm
root-container.sh     build it, with a GC root named bhxiv-container
```

## Build and start

```sh
./container/root-container.sh                      # -> containers/bhxiv-container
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
a container is a rebuild rather than a loss.  Secrets are likewise outside: `/etc/preview/env`
is bind-mounted read-only and sourced by the service before it starts — `SMTP_*`,
`GH_TOKEN`, `LEDGER_PATH`, `PREVIEW_BASE_URL`.  Without that file the service still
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

## The bind mounts are the fragile part

`guix system container --share=…/--expose=…` bakes the paths into the launcher, and
**drops a path that does not exist at start-up without a word**.  `root-container.sh`
therefore keeps the paths in one place and refuses to build when they are missing —
the alternative is a container that boots and then cannot see its database.

Known open issue: with the daemon on this host, the mounts did **not** apply — the
container came up with `/var/lib/preview` and `/etc/preview` as plain directories on
its own overlay, which means the daemon's `file-exists?` check on the source path
failed, i.e. the daemon does not see the same filesystem we do (a private `/tmp` or
`ProtectHome=` in its unit would do exactly that).  Everything else in this container
works: it boots, sshd comes up on :2224 with the banner, `/etc/issue` names it, and
`preview-web` starts and renders.  To finish the deployment either
`/srv/preview` + `/etc/preview` are created on the host and the build points at those,
or the daemon's unit is relaxed.
