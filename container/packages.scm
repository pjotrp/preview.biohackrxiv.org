;;; packages.scm --- the application packages, for the container definition
;;;
;;; `guix system container' evaluates one file and takes its last expression as the
;;; operating-system, so that file cannot also be a module exporting packages.  The
;;; packages already live in ../guix.scm, which is a script of definitions whose last
;;; expression is the application; loading it here puts those definitions in this
;;; module, and the container imports them by name instead of repeating them.
;;;
;;; Nothing in ../guix.scm is changed by this: `guix build -f guix.scm',
;;; `guix package -f guix.scm' and `guix shell -f guix.scm' keep working, and the
;;; container file uses exactly what they use.
(define-module (container packages)
  ;; `load' is what this module is for: see the comment above.
  #:declarative? #f
  #:export (preview-biohackrxiv-org xiv-publish bhxiv-gen-pdf))

;;; `current-filename' is #f here on some Guile versions: a module loaded from the load
;;; path can come from a compiled .go, and then there is no source file to ask.  Guix
;;; 1.5/Guile 3.0.10 on ischia does exactly that, and `(dirname #f)' is a hard error
;;; while evaluating the container definition.  Ask the load path instead, and keep
;;; `current-filename' for when it does answer.
(define %here
  (or (and (current-filename) (dirname (current-filename)))
      (let ((found (search-path %load-path "container/packages.scm")))
        (and found (dirname found)))
      "."))

(load (string-append %here "/../guix.scm"))
