;;; container-ssh.scm --- SSH for the minimal system containers (local copy)
;;;
;;; This is a copy of genenetwork-machines' (genenetwork services container-ssh),
;;; kept here so that building and deploying the BioHackrXiv preview container
;;; needs one repository rather than two checkouts on a GUILE_LOAD_PATH.  The
;;; behaviour is the same, deliberately: pinned host key, pinned client key,
;;; password-less root login, and the text that says which container you are in.
;;;
;;; The keys live outside the repository, in the building user's $HOME, and are
;;; fetched from there at build time:
;;;
;;;     ssh-keygen -t ecdsa   -f ~/ssh-container-key   -N ""   # the host key
;;;     ssh-keygen -t ed25519 -f ~/hello-container-key -N ""   # authorizes root
;;;
;;; A pinned host key means every rebuild presents the same key, so there is no
;;; known_hosts churn; a pinned client key means the container can be entered
;;; without a password, which is what makes it inspectable.
;;;
;;; Original: genenetwork-machines, GPL-3.0-or-later, Copyright © 2024 Pjotr Prins.
(define-module (container container-ssh)
  #:use-module (gnu)
  #:use-module (guix gexp)
  #:use-module (gnu services ssh)
  #:use-module (gnu services shepherd)
  #:export (container-ssh-service))

(define %key-directory (getenv "HOME"))

(define* (container-ssh-service #:key
                                (port-number 2222)
                                (host-key (local-file
                                           (string-append %key-directory
                                                          "/ssh-container-key")
                                           "ssh_host_ecdsa_key"))
                                (host-key.pub (local-file
                                               (string-append %key-directory
                                                              "/ssh-container-key.pub")
                                               "ssh_host_ecdsa_key.pub"))
                                (authorized-key (local-file
                                                 (string-append %key-directory
                                                                "/hello-container-key.pub")
                                                 "authorized_keys"))
                                (banner #f))
  "Return the services that give a minimal Guix system container SSH on
PORT-NUMBER: an openssh service with password-less root login for
AUTHORIZED-KEY, the pinned ECDSA HOST-KEY installed into /etc/ssh
\(GENERATE-HOST-KEYS? is #f, so every rebuild presents the same host key), and
the /var/empty and /var/run/sshd directories sshd needs when the container has no
system accounts.

This is a procedure returning services rather than a service type:
openssh-service-type has no extension point that merges configurations."
  (list
   (service openssh-service-type
            (openssh-configuration
             (port-number port-number)
             (permit-root-login #t)
             (password-authentication? #f)
             (generate-host-keys? #f)
             (authorized-keys `(("root" ,authorized-key)))
             ;; sshd shows a Banner *before* authentication, which is the point:
             ;; you learn which container you are about to enter before you are in
             ;; it.  A store path cannot tell you that.
             (extra-content (if banner "Banner /etc/issue.net\n" ""))))

   ;; The same text at boot, so the daemon's log starts by naming the container
   ;; instead of with raw boot noise.
   (if banner
       (simple-service 'container-banner
                       shepherd-root-service-type
                       (list (shepherd-service
                              (provision '(container-banner))
                              (one-shot? #t)
                              (start #~(lambda ()
                                         (display #$banner)
                                         (force-output)
                                         (call-with-output-file
                                             "/var/log/container-banner.log"
                                           (lambda (port) (display #$banner port)))
                                         #t)))))
       (simple-service 'container-banner shepherd-root-service-type '()))

   ;; The banner in the two places sshd and a login shell read it.  /etc/issue
   ;; (the console) is the container's own `issue' field.
   (if banner
       (simple-service 'container-banner-files
                       etc-service-type
                       (list (list "issue.net" (plain-file "issue.net" banner))
                             (list "motd" (plain-file "motd" banner))))
       (simple-service 'container-banner-files etc-service-type '()))

   ;; The pinned ECDSA host key, where sshd looks for it by default.
   (simple-service 'container-ssh-host-key
                   activation-service-type
                   (with-imported-modules '((guix build utils))
                     #~(begin
                         (use-modules (guix build utils))
                         (mkdir-p "/etc/ssh")
                         (copy-file #$host-key "/etc/ssh/ssh_host_ecdsa_key")
                         (chmod "/etc/ssh/ssh_host_ecdsa_key" #o600)
                         (copy-file #$host-key.pub "/etc/ssh/ssh_host_ecdsa_key.pub")
                         (chmod "/etc/ssh/ssh_host_ecdsa_key.pub" #o644))))

   ;; sshd needs the privilege separation directory /var/empty, which on a full
   ;; system is some account's home.  /var/empty must stay root-owned and
   ;; read-only: services whose users have it as their home (nginx, say) make
   ;; activation chown it, so this reset runs after the accounts are made.
   (simple-service 'container-var-empty
                   activation-service-type
                   (with-imported-modules '((guix build utils))
                     #~(begin
                         (use-modules (guix build utils))
                         (mkdir-p "/var/empty")
                         (mkdir-p "/var/run/sshd")
                         (chown "/var/empty" 0 0)
                         (chmod "/var/empty" #o555))))))
