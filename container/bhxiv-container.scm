;;; bhxiv-container.scm --- the BioHackrXiv preview service, as a system container
;;;
;;; Build and run (the flags belong with the build: `--share'/`--expose' of a path
;;; that does not exist is dropped silently, so they live in one place):
;;;
;;;     ./container/root-container.sh              # build + GC root named bhxiv-container
;;;     run-guix-container.rb --daemon 127.0.0.1:8989 --fingerprint 74f335bf \
;;;         containers/bhxiv-container
;;;
;;; What it is: the preview application (`scripts/preview-web': render a submitted
;;; repository to PDF, show it, deposit it) plus xiv-publish, which does everything
;;; that leaves the building -- Zenodo, mail, the ledger repository.  It listens on
;;; :9292 on the *host* network namespace, so a reverse proxy on the host terminates
;;; TLS exactly as it does for the other containers, and sshd is on :2224 with the
;;; pinned keys, which is how the container is inspected without a shell on the host.
;;;
;;; What it talks to: the mail server on 587, Zenodo, the ledger repository over HTTPS,
;; and GitHub weekly for the BioHackathon list.  What it deliberately does not have: the
;; database or the ledger inside the image.
;;; /var/lib/preview is a bind mount of the host's directory (see the deploy script),
;;; so a rebuilt container comes back to the same submissions and the same ledger, and
;;; a lost container is a rebuild rather than a loss.
;;;
;;; Secrets are never in the store.  /etc/preview/env, bind-mounted read-only from the
;;; host when it exists, is sourced by the service before it starts: SMTP_*, GH_TOKEN,
;;; LEDGER_PATH, LEDGER_PUSH, EDITOR_EMAIL and PREVIEW_BASE_URL live there and nowhere
;;; else.  The service also fetches bhxiv-index's _data/meetings.yml once a week and
;;; caches it in /var/lib/preview, so a submission form survives GitHub being down.  Without it the
;;; service still runs -- it just cannot send mail or push, which is the honest
;;; behaviour for a container started only to look at.

;; The application's own definitions (../guix.scm) are a *script*, not a module: loading
;; it here puts preview-biohackrxiv-org, xiv-publish and bhxiv-gen-pdf in this file's
;; module, which is all the container needs.  Going through a module that `load's it
;; (container/packages.scm) depends on late bindings surviving the module's export
;; table, which Guile 3.0.10 on ischia does not do -- the container definition then
;; fails with "preview-biohackrxiv-org: unbound variable".
;; The repository root is on the load path already (the container modules below need it),
;; so ask the load path for guix.scm: `current-filename' is #f for a compiled module and
;; `command-line' is guix's own, neither of which names this file.
(let ((root (or (getenv "PREVIEW_ROOT")
                (and (current-filename) (dirname (dirname (current-filename))))
                "..")))
  (load (string-append root "/guix.scm")))

(use-modules (container container-ssh)
             (container shepherd)
             (guix gexp)
             (guix monads)              ;run-with-store, for the profile below
             (guix profiles)
             (guix store)               ;with-store, for the profile below
             (gnu)
             (gnu services)              ;etc-service-type
             (gnu services shepherd)
             (gnu services sysctl)
             (gnu packages admin)
             (gnu packages base)
             (gnu packages bash)
             (gnu packages compression)
             (gnu packages linux)
             (gnu packages python)
             (gnu packages ssh)
             (gnu packages version-control))
(use-package-modules base bash admin compression linux python)

;;; ---------------------------------------------------------------------------
;;; What this container is, said in one place
;;; ---------------------------------------------------------------------------
;;; A store path (/gnu/store/…-run-container) is a hash: it cannot tell you which
;;; container it builds, and neither can a pid in the daemon's --list.  This text can.
;;; It is the OS's `issue' field (a console), the sshd Banner (/etc/issue.net, before
;;; you authenticate) and the container-banner service's boot line (the daemon's log),
;;; and the GC root this container is built under carries the same name.
;; The listening port is a *build* parameter, not something the environment may
;; change afterwards: the banner names it, the service binds it, and a banner that
;; says :9292 while the service listens on :9393 is worse than no banner.  Rebuilding
;; is cheap and cached; lying is not.
(define %port (or (getenv "PREVIEW_PORT") "9292"))

;; sshd's port is a build parameter for the same reason the web port is: the
;; banner names it, so two instances cannot describe themselves wrongly.
(define %ssh-port (or (getenv "PREVIEW_SSH_PORT") "2224"))

;; How the host's data reaches the service (see root-container.sh):
;;   rw         --share of the host directory (state survives a rebuild)
;;   ro         the host directory exposed read-only; everything the service
;;              writes goes to a tmpfs
;;   ephemeral  no host mount at all: the service starts empty
;; ro and ephemeral also put /tmp and /var/lib/preview on noexec tmpfs, so a
;; binary an intruder brings cannot be run by path.
(define %data-mode (or (getenv "PREVIEW_DATA_MODE") "rw"))

(define %tmpfs-options "size=4G")

;; noexec is a mount *flag*: as an `-o ...noexec' option mount(2) answers EINVAL
;; and the container does not boot.
(define %tmpfs-flags '(no-exec no-suid no-dev))

;; The uid the service runs as *inside* the container, which is also the uid its
;; files carry on the host: the bind mount is shared, so the two numbers have to be
;; the same person.  They are not, unless we say so -- the container's root is not the
;; host's root (uid mapping), which is how a ledger record was written as 65534 on
;; bosa and as root on ischia while the repository was `wrk`'s.  root-container.sh
;; exports the host user's uid; 1000 is the default it uses.
;; /api/version tells a client which build answered it, so the build has to say so: the
;; commit and the date are stamped into the start-up script, not read at run time, because
;; what a client needs to know is which image is running -- not what a checkout happens to
;; contain now.
(define %git (or (getenv "PREVIEW_GIT") "unknown"))
(define %date (or (getenv "PREVIEW_DATE") "unknown"))

(define %bhxiv-uid (string->number (or (getenv "BHXIV_UID") "1000")))
(define %bhxiv-gid (string->number (or (getenv "BHXIV_GID") (number->string %bhxiv-uid))))

(define %banner
  (string-append "bhxiv-container -- BioHackrXiv preview service (web :" %port
                 ", ssh :" %ssh-port ", data :" %data-mode ")
This is a container, not the host.  The submissions database and the ledger live on
the host, bind-mounted at /var/lib/preview; secrets come from /etc/preview/env.
The definition is preview.biohackrxiv.org/container/bhxiv-container.scm
"))

;;; ---------------------------------------------------------------------------
;;; The application, as a profile
;;; ---------------------------------------------------------------------------
;;; The runner needs the gem closure, and a gem closure is what a *profile* has:
;;; GEM_PATH is assembled by the profile hook from every gem directory in it, which
;;; no single package's wrapper can do (sinatra's dependencies are other packages'
;;; outputs).  So the service runs out of a profile rather than out of a package.
(define %app-profile
  ;; profile-derivation is monadic, so it needs a store to run in: the config is
  ;; evaluated with one, and this is the documented way to get a derivation out of a
  ;; monadic value for use in a record field.
  (with-store store
    (run-with-store
     store
     (profile-derivation
      (packages->manifest
       (list preview-biohackrxiv-org     ;preview-web, and gen-pdf through it
             bash-minimal                ;/bin/sh for the service's shell
             coreutils-minimal           ;the runner's cp, touch
             grep procps                 ;to look at a broken container
             git                         ;app.rb clones the submitted repository
             openssh-sans-x))            ;ssh client in, so an admin can work
      #:hooks %default-profile-hooks
      #:locales? #f))))

(define (profile-bin name)
  (file-append %app-profile "/bin/" name))

;;; ---------------------------------------------------------------------------
;;; The service
;;; ---------------------------------------------------------------------------
;;; Started through the profile's own etc/profile, because that is what sets GEM_PATH
;;; for the runner; and through bash rather than the wrapper directly, so that
;;; /etc/preview/env (host file, not in the store) can be sourced first.  A missing
;;; env file is not an error: the service comes up without mail and without a ledger
;;; token, which is what a container started only to look at should do.
;; The two supervisors, from this repository (a copy, so deploying this
;; container needs one checkout).  landlock-exec confines paths -- execute store
;; items only, write only the workdir, /tmp and /dev -- and seccomp-exec decides
;; on argv, so an interpreter may only run a script that is a store path.
(define %landlock-exec
  (local-file (or (getenv "LANDLOCK_EXEC")
                  (string-append (or (getenv "PREVIEW_ROOT") "..")
                                 "/container/deploy/landlock-exec.py"))))

(define %seccomp-exec
  (local-file (or (getenv "SECCOMP_EXEC")
                  (string-append (or (getenv "PREVIEW_ROOT") "..")
                                 "/container/deploy/seccomp-exec.py"))))

(define %preview-service
  (simple-service
   'preview-web
   shepherd-root-service-type
   (list (shepherd-service
          (provision '(preview-web))
          ;; warming runs beside the rest: it makes the *self-test* quick rather than
          ;; delaying it, so the service still refuses work only until it is proven good.
          (requirement '(networking bhxiv-data-owner))
          (documentation "The BioHackrXiv preview web service on :9292.")
          (start #~(make-forkexec-constructor
                    (list #$(file-append bash-minimal "/bin/bash") "-c"
                          (string-append
                           "set -a; [ -r /etc/preview/env ] && . /etc/preview/env; "
                           "set +a; "
                           ;; the banner named this port at build time, so this is
                           ;; the port the service listens on: one fact, one place.
                           "export PORT=" #$%port "; "
                           ;; Python finds no CA store in a container (/etc/ssl/certs does
                           ;; not exist) and this profile's etc/profile exports no
                           ;; SSL_CERT_* either -- measured, and the reason a deposit failed
                           ;; with "unable to get local issuer certificate".  nss-certs is
                           ;; in the profile; say where.
                           "export SSL_CERT_DIR=" #$%app-profile "/etc/ssl/certs; "
                           "export SSL_CERT_FILE=" #$%app-profile "/etc/ssl/certs/ca-certificates.crt; "
                           ". " #$%app-profile "/etc/profile; "
                           ;; HOME for the same reason: the service runs as an
                           ;; unprivileged uid and git, gems and friends look there.
                           "export HOME=${HOME:-/var/lib/preview} "
                           "PREVIEW_GIT=" #$%git " PREVIEW_DATE=" #$%date " "
                           "export PREVIEW_WORKDIR=${PREVIEW_WORKDIR:-/var/lib/preview/work} "
                           "PREVIEW_HOST=${PREVIEW_HOST:-0.0.0.0} "
                           "XDG_STATE_HOME=${XDG_STATE_HOME:-/var/lib/preview/state}; "
                           "mkdir -p \"$PREVIEW_WORKDIR\" \"$XDG_STATE_HOME\"; "
                           "exec " #$(file-append python "/bin/python3") " "
                           #$%seccomp-exec
                           " --allow-first --store-only"
                           ;; The renderer shells out through backticks
                           ;; (`sh -c 'cd ... && gen-pdf ...'`), so a shell has to
                           ;; be allowed; an interpreter *it* launches still has
                           ;; to be running a store script.
                           " --allow-name sh --allow-name bash -- "
                           #$(file-append python "/bin/python3") " "
                           #$%landlock-exec
                           ;; EXECUTE: store items only, never the writable
                           ;; /gnu/store directory.  WRITE: the data dir, /tmp
                           ;; (TeX and gen-pdf scratch; noexec) and /dev/null.
                           ;; READ: /proc and the specific /etc files a
                           ;; TLS/name lookup needs -- never /etc/preview, which
                           ;; holds the SMTP and ledger secrets.
                           " --allow-exec-dir /gnu/store"
                           " --allow-rw /var/lib/preview"
                           " --allow-rw /tmp --allow-rw /dev"
                           " --allow-ro /proc"
                           " --allow-ro /etc/ssl --allow-ro /etc/pki"
                           " --allow-ro /etc/resolv.conf --allow-ro /etc/hosts"
                           " --allow-ro /etc/nsswitch.conf --allow-ro /etc/services"
                           " --allow-ro /etc/localtime --allow-ro /etc/passwd"
                           " --allow-ro /etc/group --allow-ro /etc/gitconfig"
                           " -- "
                           #$(profile-bin "preview-web")))
                    #:user "bhxiv"
                    #:group "bhxiv"
                    #:log-file "/var/log/preview-web.log"))
          (stop #~(make-kill-destructor))
          (respawn? #t)))))

;;; ---------------------------------------------------------------------------
;;; The system
;;; ---------------------------------------------------------------------------
(operating-system
  (host-name "bhxiv-container")
  (issue (string-append %banner "
Press enter to get a shell; `herd status' shows the service, and the service's own
output is in /var/log/preview-web.log.
"))
  (timezone "Etc/UTC")
  (locale "en_US.utf8")
  (bootloader (bootloader-configuration
               (bootloader grub-bootloader)
               (targets '("/dev/sdX"))))
  (file-systems
   (append
    (list (file-system
            (device (file-system-label "does-not-matter"))
            (mount-point "/")
            (type "ext4")))
    (list (file-system
            (device "tmpfs")
            (mount-point "/tmp")
            (type "tmpfs")
            (options %tmpfs-options)
            (flags %tmpfs-flags)
            (needed-for-boot? #t)))
    (if (string=? %data-mode "rw")
        '()
        (list (file-system
                (device "tmpfs")
                (mount-point "/var/lib/preview")
                (type "tmpfs")
                (options %tmpfs-options)
                (flags %tmpfs-flags)
                (needed-for-boot? #t))))
    %base-file-systems))

  ;; PID 1 with the self-pipe signal variant, as the genenetwork containers do: the
  ;; stock shepherd relies on signals a container's PID 1 does not always get.
  (essential-services
   (modify-services (operating-system-default-essential-services
                     this-operating-system)
     (shepherd-root-service-type config =>
       (shepherd-configuration
        (inherit config)
        (shepherd shepherd-for-containers)))))

  ;; Only what is needed to look at a container that has gone wrong.  The service
  ;; itself runs from its profile, not from here.
  (packages (list bash-minimal coreutils-minimal grep procps))

  ;; An ordinary account whose uid is the host user's, so a file written here is the
  ;; host user's file there.  This is the genenetwork pattern (see cgit.scm and
  ;; genecup.scm): the service runs as a named user, and the data directory is given
  ;; to that user at activation.
  (groups (append (list (user-group (name "bhxiv") (id %bhxiv-gid)))
                  %base-groups))
  (users (append %base-user-accounts
                 (list (user-account
                        (name "bhxiv")
                        (uid %bhxiv-uid)
                        (group "bhxiv")
                        (home-directory "/var/lib/preview")
                        (shell #~(string-append #$bash-minimal "/bin/bash"))
                        (comment "BioHackrXiv preview service")))))

  (services
   (append
    (list %preview-service
          ;; /var/lib/preview is a bind mount of the host's directory, so its owner is
          ;; a fact about the host that has to be made true here as well: a mount that
          ;; arrives owned by another uid is a service that cannot write to its own
          ;; database.  Recursive, because it is not only the directories: the runner
          ;; starts with `chmod_R u+w' over its work directory, and it cannot chmod a
          ;; file that arrived owned by root -- that is exactly how the first attempt
          ;; at this failed with "Operation not permitted ... /var/lib/preview/work/public".
          ;; A one-shot shepherd job rather than an activation snippet: activation
          ;; runs before the services and its failures are quiet, and this has to be
          ;; true *and seen to be true*.  `herd status' shows it, a failure is a failed
          ;; start with shepherd's own message, and preview-web waits for it.
          ;; The first render after a start pays for reading TeX Live out of the store:
          ;; measured 42 s against 3 s once the page cache is warm.  Those reads are the
          ;; whole cost -- nothing is compiled at boot, the store is already built -- so
          ;; reading the tree once, in the background of a boot nobody is waiting on, is
          ;; the cheapest warm-up there is.  ischia has 251 GiB of RAM idle.
          (simple-service 'bhxiv-warm-texlive shepherd-root-service-type
                          (list (shepherd-service
                                 (provision '(bhxiv-warm-texlive))
                                 (requirement '(file-systems))
                                 (one-shot? #t)
                                 (documentation "Read the TeX Live tree so the first render is warm.")
                                 (start #~(lambda ()
                                            (let ((status (system*
                                                           #$(file-append bash-minimal "/bin/bash")
                                                           "-c"
                                                           (string-append
                                                            "shopt -s nullglob; "
                                                            "for dir in /gnu/store/*texlive-bin*/share; do "
                                                            "  #$(file-append findutils "/bin/find")"
                                                            " \"$dir\" -type f -exec cat {} + >/dev/null 2>&1; "
                                                            "done; exit 0"))))
                                              (and (integer? status) (zero? status))))))))
          (simple-service 'bhxiv-data-owner shepherd-root-service-type
                          (list (shepherd-service
                                 (provision '(bhxiv-data-owner))
                                 (requirement '(file-systems))
                                 (one-shot? #t)
                                 (documentation "Give the bind-mounted data to the service's uid.")
                                 (start #~(lambda ()
                                            (let ((status (system*
                                                           #$(file-append
                                                              coreutils-minimal "/bin/chown")
                                                           "-R"
                                                           #$(string-append
                                                              (number->string %bhxiv-uid)
                                                              ":"
                                                              (number->string %bhxiv-gid))
                                                           "/var/lib/preview")))
                                              (and (integer? status) (zero? status))))))))
          ;; The ledger is a bind mount owned by the host's user, and inside this
          ;; container we are a different uid, so git calls it "dubious ownership" and
          ;; refuses to commit -- which is how a withdrawal was written to disk and never
          ;; pushed.  xiv-publish now passes `-c safe.directory' on every git call it
          ;; makes; this says the same for anyone who logs in and runs git by hand.
          (simple-service 'bhxiv-gitconfig etc-service-type
                          (list `("gitconfig"
                                  ,(plain-file "gitconfig"
                                               (string-append
                                                "[safe]\n"
                                                "\tdirectory = /var/lib/preview/ledger\n"))))))
    ;; sshd on 2224 with the pinned keys, and the banner in the two places sshd and
    ;; a login shell read it.
    (container-ssh-service #:port-number (string->number %ssh-port)
                           #:banner %banner)
    (list
     ;; In a container the stock sysctl service (walks /etc/sysctl.d) and udev
     ;; (coldplug on the static /dev the runtime sets up) hang the boot:
     ;; urandom-seed needs udev, user-processes needs urandom-seed, sshd needs
     ;; user-processes.  No-ops in their place keep the dependency graph intact.
     (simple-service 'container-udev
                     shepherd-root-service-type
                     (list (shepherd-service
                            (provision '(udev))
                            (one-shot? #t)
                            (start #~(const #t))))))
    (modify-services %base-services
      ;; The guix service's activation runs `guix archive --generate-key' at every
      ;; boot, which stalls a container; and there is no daemon in here anyway.
      (delete guix-service-type)
      (delete sysctl-service-type)
      (delete udev-service-type)))))
