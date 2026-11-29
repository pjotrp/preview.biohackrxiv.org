;;; shepherd.scm --- PID 1 for a container built by the run-guix-container daemon
;;;
;;; shepherd 1.0.9 as PID 1 reads SIGCHLD through signalfd(2), and in the daemon's
;;; sandbox (nested containers) that wake-up never fires: children are reaped but the
;;; service monitor never learns, so any start that waits for a child's exit status
;;; blocks in "starting" forever.  Forcing the classic sigaction + self-pipe mechanism
;;; (SHEPHERD_DISABLE_SIGNALFD, an escape hatch upstream still honours) is what makes
;;; a container boot here at all.
;;;
;;; A copy of `shepherd-for-containers' from genenetwork-machines, kept local so that
;;; this repository builds its container on its own.  Original: GPL-3.0-or-later,
;;; Copyright © 2024 Pjotr Prins.
(define-module (container shepherd)
  #:use-module ((gnu packages admin) #:select (shepherd-1.0))
  #:use-module (guix gexp)              ;#~ in the phases below
  #:use-module (guix packages)
  #:use-module (guix utils)
  #:export (shepherd-for-containers))

(define shepherd-for-containers
  (package
    (inherit shepherd-1.0)
    (arguments
     (substitute-keyword-arguments (package-arguments shepherd-1.0)
       ;; The upstream test suite does not survive the daemon's build sandbox; the
       ;; container's own smoke test covers the deployment instead.
       ((#:tests? _ #f) #f)
       ((#:phases phases #~%standard-phases)
        #~(modify-phases #$phases
            (add-after 'unpack 'prefer-self-pipe-signals
              (lambda _
                (substitute* "modules/shepherd.scm"
                  (("\\(getenv \\\"SHEPHERD_DISABLE_SIGNALFD\\\"\\)") "1"))
                ;; Rewriting the file makes it newer than the prebuilt man pages, and
                ;; `make' would want help2man (not among the native inputs) to
                ;; regenerate them.  Reset the timestamp to the unpack time.
                (utime "modules/shepherd.scm" 1 1)))))))))
