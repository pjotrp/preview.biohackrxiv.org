#!/usr/bin/env -S guile --no-auto-compile -s
!#
;;; filter-container-launcher --- a run-container that mounts only the
;;; container's own closure in /gnu/store.
;;;
;;; A `guix system container' launcher bind-mounts the *whole* host store: the
;;; generated script carries
;;;
;;;   ("/gnu/store" "/gnu/store" "none" (bind-mount read-only) #f #f #f #t preen)
;;;
;;; among its file-system specs, so the container sees every store item the
;;; host has (91 834 on bosa, 169 GiB) while it uses ~383 (2.5 GiB), compilers
;;; and interpreters included.  This script replaces that one spec with one
;;; bind mount per item of the launcher's own closure.
;;;
;;; The spec list moves to a separate store item (`container-store-specs') that
;;; the launcher reads:
;;;
;;;   (map spec->file-system (call-with-input-file "<specs>" read))
;;;
;;; because the embedded list is ~40 KiB and run-guix-container's daemon reads
;;; only the first 64 KiB of a launcher when validating it -- a 74 KiB
;;; launcher is rejected as "not a Guix container launcher".  Everything else
;;; stays byte for byte as generated: the guile shebang, the GUIX_NEW_SYSTEM
;;; assignment, the call to call-with-container.  The output is a store item
;;; named <hash>-run-container, so the daemon still validates and starts it.
;;;
;;; Usage:
;;;
;;;   guix repl -- filter-container-launcher.scm /gnu/store/<hash>-run-container
;;;
;;; prints the store path of the filtered launcher; start it like the original.
;;; Fails loudly when Guix's template lacks the expected anchors, so a Guix
;;; upgrade breaks this build rather than the container's boot.

(define-module (deploy filter-container-launcher)
  #:use-module (guix store)
  #:use-module (guix monads)
  #:use-module (guix gexp)
  #:use-module (guix derivations)
  #:use-module (srfi srfi-1)
  #:use-module (ice-9 match))

(define %store-spec
  "(\"/gnu/store\" \"/gnu/store\" \"none\" (bind-mount read-only) #f #f #f #t preen)")

(define %specs-anchor "(map spec->file-system ")

(define %helpers
  ;; Plain Guile: a computed-file builder does not import (guix build utils)
  ;; or (srfi srfi-13), and none of this needs them.
  #~(begin
      (use-modules (ice-9 textual-ports))

      (define (find-substring haystack needle)
        (let ((h (string-length haystack))
              (n (string-length needle)))
          (let loop ((i 0))
            (cond ((> (+ i n) h) #f)
                  ((string=? (substring haystack i (+ i n)) needle) i)
                  (else (loop (+ i 1)))))))

      ;; Index just past the paren that closes TEXT[START], or #f.
      (define (matching-paren text start)
        (let loop ((i start) (depth 0))
          (cond ((>= i (string-length text)) #f)
                ((char=? (string-ref text i) #\() (loop (+ i 1) (+ depth 1)))
                ((char=? (string-ref text i) #\))
                 (if (= depth 1) (+ i 1) (loop (+ i 1) (- depth 1))))
                (else (loop (+ i 1) depth)))))

      ;; (start . end) of the "(quote (...))" spec list, or #f.  The anchor
      ;; ends just before it: "(map spec->file-system |(quote (...))".
      (define (quoted-specs-span text)
        (let ((at (find-substring text #$%specs-anchor)))
          (and at
               (let ((start (+ at (string-length #$%specs-anchor))))
                 (and (string=? (substring text start (+ start 7)) "(quote ")
                      (let ((end (matching-paren text start)))
                        (and end (cons start end))))))))))

(define (specs-item launcher items)
  "Store item holding the file-system spec list: LAUNCHER's own list with the
whole-store bind replaced by one bind per item in ITEMS."
  (computed-file "container-store-specs"
    #~(begin
        #$%helpers
        (define text (call-with-input-file #$launcher get-string-all))
        (define span (quoted-specs-span text))
        (unless span
          (error "filter-container-launcher: no quoted spec list after the
spec->file-system call; Guix's launcher template changed"))
        (define quoted (substring text (car span) (cdr span)))
        (define at (find-substring quoted #$%store-spec))
        (unless at
          (error "filter-container-launcher: the whole-store spec is not in the
launcher; Guix's template changed"))
        (define (items->specs items)
          ;; Just the specs, space-separated: this is spliced into the list
          ;; that is already open in QUOTED, so no parentheses of its own.
          (let loop ((items items)
                     (out ""))
            (if (null? items)
                out
                (loop (cdr items)
                      (string-append
                       out
                       (format #f "(~s ~s \"none\" (bind-mount read-only) \
#f #f #f #t preen) "
                               (car items) (car items)))))))
        (define inner (string-append (substring quoted 0 at)
                                     (items->specs '#$(sort items string<?))
                                     (substring quoted
                                                (+ at (string-length
                                                       #$%store-spec)))))
        ;; QUOTED is "(quote (…))": keep the list itself, which is the datum
        ;; that `read' returns at run time.
        (define body (substring inner (string-length "(quote ")
                                (- (string-length inner) 1)))
        (call-with-output-file #$output
          (lambda (out) (display body out))))))

(define (filtered-launcher launcher specs)
  "LAUNCHER with its quoted spec list replaced by a read from SPECS."
  (computed-file "run-container"
    #~(begin
        #$%helpers
        (define text (call-with-input-file #$launcher get-string-all))
        (define span (quoted-specs-span text))
        (unless span
          (error "filter-container-launcher: no quoted spec list after the
spec->file-system call; Guix's launcher template changed"))
        (call-with-output-file #$output
          (lambda (out)
            (display (string-append
                      (substring text 0 (car span))
                      (format #f "(call-with-input-file ~s read)" #$specs)
                      (substring text (cdr span)))
                     out)))
        (chmod #$output #o555))))

(define %prune-patterns
  ;; The only items this container must not carry: the compilers.  A running
  ;; preview service renders papers with pandoc and TeX Live, so those stay --
  ;; unlike the GeneNetwork containers, whose prune list also drops ghc/pandoc.
  ;;
  ;; gcc arrives in this container's own closure through `shared-mime-info`'s
  ;; output, which names /gnu/store/…-gcc-14.3.0 (a build-time reference that
  ;; survives in the installed binary); the -lib output, which libgcc_s and
  ;; libstdc++ come from, is kept by the "-lib" rule in `pruned?'.
  '("gcc" "g++" "clang" "clang-toolchain" "llvm" "binutils" "gdb"
    "gfortran" "tcc"))

(define (find-string haystack needle)
  "Index of NEEDLE in HAYSTACK, or #f."
  (let ((h (string-length haystack))
        (n (string-length needle)))
    (let loop ((i 0))
      (cond ((> (+ i n) h) #f)
            ((string=? (substring haystack i (+ i n)) needle) i)
            (else (loop (+ i 1)))))))

(define (name-matches? name pattern)
  "True when NAME, a store file name of the form HASH-NAME-VERSION, is PATTERN.

The hash is still on the front (basename keeps it), so the pattern is matched
after a dash: \"-gcc-\", not \"gcc-\"."
  (and (find-string name (string-append "-" pattern "-")) #t))

(define (pruned? item)
  "True when ITEM is a package this container does not carry.

Library outputs (names ending in \"-lib\") are always kept: libgcc_s and
libstdc++ are what everything links against, and are not a compiler."
  (let ((name (basename item)))
    (and (not (string-suffix? "-lib" name))
         (any (lambda (pattern) (name-matches? name pattern))
              %prune-patterns))))

(define (prune store items)
  "ITEMS without the packages in %prune-patterns and without what only they
pulled in.  The walk does not descend into a pruned item, so its exclusive
dependencies leave too; everything a kept item really needs stays."
  (let* ((refs (map (lambda (item) (cons item (references store item))) items))
         (children (lambda (item)
                     (let ((pair (assq item refs)))
                       (if pair (cdr pair) '()))))
         (roots (remove pruned? items)))
    (let loop ((todo roots) (seen '()))
      (cond ((null? todo) seen)
            ((member (car todo) seen) (loop (cdr todo) seen))
            (else
             (let ((item (car todo)))
               ;; A pruned item reached through a *kept* parent must not be
               ;; added either: the point is that it is not mounted, and its
               ;; children are not followed.
               (loop (append (if (pruned? item) '() (children item))
                             (cdr todo))
                     (if (pruned? item) seen (cons item seen)))))))))

(define (main)
  (match (command-line)
    ((_ launcher)
     (with-store store
       (let* ((closure (requisites store (list launcher)))
              (items (sort (prune store closure) string<?))
              (specs (run-with-store store
                       (lower-object (specs-item launcher items))))
              (drv   (run-with-store store
                       (lower-object (filtered-launcher launcher specs))))
              (out   (derivation->output-path drv)))
         (format (current-error-port)
                 "filter-container-launcher: ~a items in the closure, ~a \
mounted, ~a pruned~%"
                 (length closure) (length items)
                 (- (length closure) (length items)))
         (build-derivations store (list specs drv))
         (format #t "~a~%" out))))
    (_
     (format (current-error-port)
             "usage: guix repl -- filter-container-launcher.scm \
/gnu/store/<hash>-run-container~%")
     (exit 2))))

;;; ---------------------------------------------------------------------------
;;; Run only when this file is the program.
;;;
;;; A .scm file here is not inert: whatever loads it -- a channel build, `guix
;;; pull', a REPL import -- executes its top-level forms, and this script opens
;;; a store connection and builds derivations, which broke every build that
;;; merely touched the tree (hence the module above).  The entry point is
;;; therefore behind a check on argv[0]: when the file is run, argv[0] is the
;;; script; when something else loads it, argv[0] is that program.
;;;
;;; Not `-e main' in the shebang: with a define-module file Guile looks `main'
;;; up in (guile-user) and fails with "Unbound variable: main".  Not
;;; (current-filename) either: Guile loads the auto-compiled .go, where it is
;;; #f -- including when it runs the script.

(define %program-name "filter-container-launcher.scm")

(let ((argv0 (and (pair? (command-line)) (car (command-line)))))
  (when (and (string? argv0)
             (string=? (basename argv0) %program-name))
    (main)))
