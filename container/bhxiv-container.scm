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

(use-modules (container container-ssh)
             (container packages)
             (container shepherd)
             (guix gexp)
             (guix monads)              ;run-with-store, for the profile below
             (guix profiles)
             (guix store)               ;with-store, for the profile below
             (gnu)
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

(define %banner
  (string-append "bhxiv-container -- BioHackrXiv preview service (web :" %port ", ssh :2224)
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
(define %preview-service
  (simple-service
   'preview-web
   shepherd-root-service-type
   (list (shepherd-service
          (provision '(preview-web))
          (requirement '(networking))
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
                           "export PREVIEW_WORKDIR=${PREVIEW_WORKDIR:-/var/lib/preview/work} "
                           "PREVIEW_HOST=${PREVIEW_HOST:-0.0.0.0} "
                           "XDG_STATE_HOME=${XDG_STATE_HOME:-/var/lib/preview/state}; "
                           "mkdir -p \"$PREVIEW_WORKDIR\" \"$XDG_STATE_HOME\"; "
                           "exec " #$(profile-bin "preview-web")))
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
  (file-systems (cons (file-system
                        (device (file-system-label "does-not-matter"))
                        (mount-point "/")
                        (type "ext4"))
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

  (services
   (append
    (list %preview-service)
    ;; sshd on 2224 with the pinned keys, and the banner in the two places sshd and
    ;; a login shell read it.
    (container-ssh-service #:port-number 2224 #:banner %banner)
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
