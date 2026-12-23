#lang racket/base

;; Linux package formats: AppImage (appimagetool / linuxdeploy), deb
;; (dpkg-deb), and rpm (rpmbuild), all sharing one /usr-style staging tree,
;; with a tar.gz fallback when no toolchain exists. Each format degrades
;; independently; one failing tool never blocks the others. Package metadata
;; text lives in linux-package-metadata.

(require racket/file
         racket/list
         racket/path
         racket/string
         "archive-fallback.rkt"
         "build-tools.rkt"
         (only-in "linux-package-metadata.rkt"
                  deb-arch-name
                  deb-control
                  desktop-entry
                  icon-png-bytes
                  png-dimensions
                  rpm-spec
                  sanitize-package-name))

(provide make-linux-installer
         linux-staging-tree
         appimage-apprun)

;; POSIX permission bits only exist on Unix hosts; Windows raises for
;; anything beyond the write bits, and the staging tree is exercised
;; cross-platform as pure file work.
(define (set-executable-mode! path)
  (unless (eq? (system-type 'os) 'windows)
    (file-or-directory-permissions path #o755)))

;; AppRun runs from the mounted AppDir, so it must resolve the payload
;; relative to itself. A hard-coded /usr/lib path would execute the host's
;; files (or nothing) instead of the AppImage contents.
(define (appimage-apprun app-name)
  (format
   "#!/bin/sh\nAPPDIR=\"${APPDIR:-$(cd \"$(dirname \"$0\")\" && pwd)}\"\nexec \"$APPDIR/usr/lib/~a/bin/~a\" \"$@\"\n"
   app-name
   app-name))

(define (make-linux-installer out-dir app-name version publisher identifier [icon-path #f])
  (define dist (path->complete-path out-dir))
  (define artifacts
    (filter values
            (list (linux-appimage! dist app-name icon-path)
                  (linux-deb! dist app-name version publisher identifier icon-path)
                  (linux-rpm! dist app-name version publisher identifier icon-path))))
  (cond
    [(pair? artifacts)
     (for ([artifact (in-list artifacts)])
       (fprintf (current-error-port) "[glaze] Linux package: ~a\n" artifact))
     (first artifacts)]
    [else
     (display "[glaze] No Linux packaging toolchain found "
              "(appimagetool / dpkg-deb / rpmbuild); "
              (current-error-port))
     (displayln "producing a .tar.gz instead." (current-error-port))
     (archive-directory dist app-name "tar.gz")]))

;; ---- staging tree shared by deb / rpm / AppImage ----

;; Build a /usr-style tree outside dist: the whole runtime lands in
;; /usr/lib/<app>, a shell wrapper at /usr/bin/<app> keeps raco
;; distribute's relative bin/ + lib/ layout intact, and a desktop entry
;; plus hicolor icon integrate with the desktop environment.
;; The hicolor bucket an icon lands in: a product PNG keeps its own pixel
;; size; without one (or with unreadable dimensions) the generated
;; placeholder stays in 64x64. Shared by the staging tree and the AppDir
;; root icon copy so both always agree.
(define (linux-icon-bucket app-name icon-path)
  (let-values ([(w h) (png-dimensions (if (and icon-path (file-exists? icon-path))
                                          (file->bytes icon-path)
                                          (icon-png-bytes)))])
    (if (and w h)
        (format "~ax~a" w h)
        "64x64")))

(define (linux-icon-rel-path app-name icon-path)
  (build-path "usr"
              "share"
              "icons"
              "hicolor"
              (linux-icon-bucket app-name icon-path)
              "apps"
              (string-append (sanitize-package-name app-name) ".png")))

(define (linux-staging-tree dist app-name [icon-path #f])
  (define root (make-temporary-file "glaze-pkg-~a" 'directory))
  (define lib-dir (build-path root "usr" "lib" app-name))
  (make-directory* lib-dir)
  (define artifact-suffixes '(".AppImage" ".deb" ".rpm" ".msi" ".exe" ".zip" ".tar.gz"))
  (define (artifact? path)
    (define name (path->string (file-name-from-path path)))
    (or (string=? name "AppDir")
        (for/or ([suffix (in-list artifact-suffixes)])
          (string-suffix? name suffix))))
  (for ([entry (in-list (directory-list dist))])
    (unless (artifact? entry)
      (copy-directory/files (build-path dist entry) (build-path lib-dir entry))))
  (define exe (build-path lib-dir "bin" app-name))
  (and
   (file-exists? exe)
   (let ()
     (define bin-dir (build-path root "usr" "bin"))
     (make-directory* bin-dir)
     (define wrapper (build-path bin-dir app-name))
     (call-with-output-file
      wrapper
      (lambda (out) (fprintf out "#!/bin/sh\nexec /usr/lib/~a/bin/~a \"$@\"\n" app-name app-name))
      #:exists 'replace)
     (set-executable-mode! wrapper)
     ;; The shipped agent CLI (build-app names it <app>-cli) rides in the
     ;; runtime tree; give it a /usr/bin wrapper so it is on PATH like the
     ;; app. Only present when the dist actually carries one.
     (define cli-name (string-append app-name "-cli"))
     (define cli-exe (build-path lib-dir "bin" cli-name))
     (when (file-exists? cli-exe)
       (define cli-wrapper (build-path bin-dir cli-name))
       (call-with-output-file
        cli-wrapper
        (lambda (out) (fprintf out "#!/bin/sh\nexec /usr/lib/~a/bin/~a \"$@\"\n" app-name cli-name))
        #:exists 'replace)
       (set-executable-mode! cli-wrapper))
     (define apps-dir (build-path root "usr" "share" "applications"))
     (make-directory* apps-dir)
     (call-with-output-file (build-path apps-dir (string-append app-name ".desktop"))
                            (lambda (out)
                              (display (desktop-entry app-name (sanitize-package-name app-name)) out))
                            #:exists 'replace)
     (define icon-rel (linux-icon-rel-path app-name icon-path))
     (define icon-abs (build-path root icon-rel))
     (make-directory* (path-only icon-abs))
     (call-with-output-file icon-abs
                            (lambda (out)
                              (write-bytes (if (and icon-path (file-exists? icon-path))
                                               (file->bytes icon-path)
                                               (icon-png-bytes))
                                           out))
                            #:exists 'replace)
     root)))

;; ---- format builders (each degrades to #f) ----

(define (linux-deb! dist app-name version publisher identifier [icon-path #f])
  (with-handlers ([exn:fail? (lambda (e)
                               (fprintf (current-error-port)
                                        "[glaze] deb packaging unavailable: ~a\n"
                                        (exn-message e))
                               #f)])
    (define dpkg-deb (find-executable-path "dpkg-deb" #f))
    (and dpkg-deb
         (let ()
           (define root (linux-staging-tree dist app-name icon-path))
           (and root
                (dynamic-wind
                 (lambda () (void))
                 (lambda ()
                   (make-directory* (build-path root "DEBIAN"))
                   (call-with-output-file
                    (build-path root "DEBIAN" "control")
                    (lambda (out)
                      (display (deb-control app-name version publisher (deb-arch-name)) out))
                    #:exists 'replace)
                   (define deb-path (build-path dist (string-append app-name ".deb")))
                   (and (run dpkg-deb "--root-owner-group" "--build" root (path->string deb-path))
                        (file-exists? deb-path)
                        deb-path))
                 (lambda () (delete-tree-quietly! root))))))))

(define (linux-rpm! dist app-name version publisher identifier [icon-path #f])
  (with-handlers ([exn:fail? (lambda (e)
                               (fprintf (current-error-port)
                                        "[glaze] rpm packaging unavailable: ~a\n"
                                        (exn-message e))
                               #f)])
    (define rpmbuild (find-executable-path "rpmbuild" #f))
    (and rpmbuild
         (let ()
           (define root (linux-staging-tree dist app-name icon-path))
           (and root
                (dynamic-wind
                 (lambda () (void))
                 (lambda ()
                   (define top (make-temporary-file "glaze-rpm-~a" 'directory))
                   (for ([sub (in-list '("BUILD" "RPMS" "SOURCES" "SPECS" "SRPMS"))])
                     (make-directory* (build-path top sub)))
                   (define spec-path (build-path top "SPECS" (string-append app-name ".spec")))
                   (call-with-output-file
                    spec-path
                    (lambda (out)
                      (display
                       (rpm-spec app-name
                                 version
                                 publisher
                                 root
                                 (linux-icon-bucket app-name icon-path)
                                 #:extra-bin
                                 (if (file-exists?
                                      (build-path root "usr" "bin" (string-append app-name "-cli")))
                                     (list (string-append app-name "-cli"))
                                     '()))
                       out))
                    #:exists 'replace)
                   (define ok?
                     (run rpmbuild
                          "-bb"
                          (path->string spec-path)
                          "--define"
                          (string-append "_topdir " (path->string top))))
                   (define rpm-path (build-path dist (string-append app-name ".rpm")))
                   (when ok?
                     (define candidate
                       (let loop ([dir (build-path top "RPMS")])
                         (append-map (lambda (entry)
                                       (define full (build-path dir entry))
                                       (cond
                                         [(directory-exists? full) (loop full)]
                                         [(string-suffix? (path->string entry) ".rpm") (list full)]
                                         [else '()]))
                                     (directory-list dir))))
                     (when (pair? candidate)
                       (copy-file (first candidate) rpm-path #t)))
                   (and (file-exists? rpm-path) rpm-path))
                 (lambda () (delete-tree-quietly! root))))))))

(define (linux-appimage! dist app-name [icon-path #f])
  (with-handlers ([exn:fail? (lambda (e)
                               (fprintf (current-error-port)
                                        "[glaze] AppImage packaging unavailable: ~a\n"
                                        (exn-message e))
                               #f)])
    (define tool (find-tool "appimagetool" "linuxdeploy"))
    (and
     tool
     (let ()
       (define root (linux-staging-tree dist app-name icon-path))
       (and root
            (dynamic-wind
             (lambda () (void))
             (lambda ()
               ;; AppDir: the /usr tree plus the desktop entry, icon,
               ;; and AppRun at the root, which is what appimagetool
               ;; and desktop launchers expect.
               (define appdir (build-path dist "AppDir"))
               (when (directory-exists? appdir)
                 (delete-tree-quietly! appdir))
               (make-directory* appdir)
               (copy-directory/files (build-path root "usr") (build-path appdir "usr"))
               (call-with-output-file
                (build-path appdir (string-append app-name ".desktop"))
                (lambda (out) (display (desktop-entry app-name (sanitize-package-name app-name)) out))
                #:exists 'replace)
               (copy-file (build-path root (linux-icon-rel-path app-name icon-path))
                          (build-path appdir (string-append (sanitize-package-name app-name) ".png"))
                          #t)
               (call-with-output-file (build-path appdir "AppRun")
                                      (lambda (out) (display (appimage-apprun app-name) out))
                                      #:exists 'replace)
               (set-executable-mode! (build-path appdir "AppRun"))
               (define appimage-path (build-path dist (string-append app-name ".AppImage")))
               (define ok?
                 (case tool
                   [("appimagetool")
                    ;; appimagetool ships AS an AppImage; hosts without
                    ;; FUSE (CI runners, containers) must run it via
                    ;; self-extraction instead of a runtime mount.
                    (putenv "APPIMAGE_EXTRACT_AND_RUN" "1")
                    (run (find-executable-path "appimagetool" #f)
                         (path->string appdir)
                         (path->string appimage-path))]
                   [else
                    (putenv "OUTPUT" (path->string appimage-path))
                    (run (find-executable-path "linuxdeploy" #f)
                         "--appdir"
                         (path->string appdir)
                         "--output"
                         "appimage")]))
               (and ok? (file-exists? appimage-path) appimage-path))
             (lambda () (delete-tree-quietly! root))))))))
