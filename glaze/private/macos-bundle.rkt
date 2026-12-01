#lang racket/base

;; macOS staging and installer formats: assemble the canonical .app bundle
;; from `raco distribute` output, patch its Info.plist, and produce the dmg
;; (branded drag-to-install layout, create-dmg, plain hdiutil, or the archive
;; fallback).

(require racket/file
         racket/list
         racket/system
         racket/path
         racket/port
         racket/string
         "archive-fallback.rkt"
         "build-tools.rkt"
         (only-in "macos-bundle-metadata.rkt" macos-info-plist)
         (only-in "windows-installer-metadata.rkt" dmg-style-applescript))

(provide assemble-macos-bundle
         post-process-macos-bundle
         make-macos-installer
         create-branded-dmg!
         stage-dmg-root
         dmg-volume-name
         detach-dmg!)

;; Assemble a canonical macOS .app bundle from whatever `raco distribute`
;; produced. Current versions lay out <dist>/bin/<name> + <dist>/lib/; older
;; ones differ — the launcher's library rpath (@executable_path/../lib) has
;; the same depth in Contents/MacOS as in bin/, so moving both preserves
;; resolution either way. Also writes the base Info.plist (name, bundle id,
;; executable, versions) and PkgInfo; the icon and remaining plist keys are
;; patched afterwards by post-process-macos-bundle.
(define (assemble-macos-bundle out-dir app-name version [url-schemes '()])
  (define dist (path->complete-path out-dir))
  (define dist-bin (build-path dist "bin"))
  (define dist-lib (build-path dist "lib"))
  (define bundle (build-path dist (string-append app-name ".app")))
  (define contents (build-path bundle "Contents"))
  (define macos-dir (build-path contents "MacOS"))
  (define exe-src (build-path dist-bin app-name))
  (unless (file-exists? exe-src)
    (error 'build-app "macOS bundle assembly failed: no executable at ~a" exe-src))
  ;; Rebuilding into the same dist must replace the previous bundle: on
  ;; macOS rename-file-or-directory refuses an existing destination, so a
  ;; second `raco glaze build` used to fail after the app already existed.
  (when (directory-exists? bundle)
    (delete-directory/files bundle))
  (make-directory* macos-dir)
  (rename-file-or-directory exe-src (build-path macos-dir app-name))
  (file-or-directory-permissions
   (build-path macos-dir app-name)
   (bitwise-ior (file-or-directory-permissions (build-path macos-dir app-name) 'bits) user-write-bit))
  (when (directory-exists? dist-lib)
    (rename-file-or-directory dist-lib (build-path contents "lib")))
  (delete-directory/files dist-bin)
  (call-with-output-file (build-path contents "PkgInfo")
                         (lambda (o) (display "APPL????" o))
                         #:exists 'replace)
  (call-with-output-file (build-path contents "Info.plist")
                         (lambda (o) (display (macos-info-plist app-name version url-schemes) o))
                         #:exists 'replace))

;; On macOS, after raco distribute, patch Info.plist for app name, bundle id,
;; version, and (optionally) LSUIElement so the tray app can be a pure
;; menu-bar app. No-op on non-macOS or if the bundle/plist is absent.
(define (post-process-macos-bundle out-dir app-name icon [version #f])
  (define bundle (build-path out-dir (string-append app-name ".app")))
  (define plist (build-path bundle "Contents" "Info.plist"))
  (when (file-exists? plist)
    (define pb (find-executable-path "PlistBuddy" #f))
    (when pb
      (define (plist-set key val)
        (system* pb "-c" (format "Set :~a ~a" key val) plist))
      (with-handlers ([exn:fail? void])
        (plist-set "CFBundleName" app-name)
        (plist-set "CFBundleDisplayName" app-name)
        (plist-set "CFBundleIdentifier" (string-append "io.glaze." app-name))
        (when version
          (plist-set "CFBundleShortVersionString" version)
          (plist-set "CFBundleVersion" version)))
      (when (and icon (file-exists? icon))
        ;; Copy the icon into Resources and reference it.
        (define icns-name (path->string (file-name-from-path icon)))
        (define res-dir (build-path bundle "Contents" "Resources"))
        (make-directory* res-dir)
        (call-with-output-file (build-path res-dir icns-name)
                               (lambda (out)
                                 (call-with-input-file icon (lambda (in) (copy-port in out))))
                               #:exists 'replace)
        (with-handlers ([exn:fail? void])
          (system* pb "-c" (format "Set :CFBundleIconFile ~a" icns-name) plist))))))

;; macOS: branded drag-to-install layout when a background is declared,
;; else prefer create-dmg, then plain hdiutil; else zip the .app.
;; A volume name that is unique per build. Reusing the bare application name
;; collides with a mounted image from an earlier build and makes hdiutil fail
;; with "Resource busy" instead of replacing the output.
(define (dmg-volume-name app-name version)
  (string-append app-name " " version))

;; Finder and indexing services can briefly hold the mounted image busy.
;; Never convert a still-mounted image, and never force an unmount.
(define (detach-dmg! hdiutil mount #:run [run-command run] #:sleep [pause sleep])
  (let loop ([remaining 5])
    (cond
      [(run-command hdiutil "detach" mount) #t]
      [(= remaining 1) #f]
      [else
       (pause 1)
       (loop (sub1 remaining))])))

(define (make-macos-installer out-dir app-name version [dmg-background #f])
  (define dist (path->complete-path out-dir))
  (define bundle (build-path dist (string-append app-name ".app")))
  (define dmg-path (build-path dist (string-append app-name ".dmg")))
  (define volume-name (dmg-volume-name app-name version))
  (cond
    [(and dmg-background (find-executable-path "hdiutil" #f))
     (create-branded-dmg! (find-executable-path "hdiutil" #f)
                          dmg-background
                          bundle
                          dmg-path
                          app-name
                          volume-name)]
    [(find-tool "create-dmg")
     (and (run (find-executable-path "create-dmg" #f)
               "--volname"
               volume-name
               (path->string dmg-path)
               (path->string bundle))
          dmg-path)]
    [(find-tool "hdiutil")
     (define staging (make-temporary-file "glaze-dmg-~a" 'directory))
     (define rw-image #f)
     (define detached? #f)
     (dynamic-wind void
                   (lambda ()
                     (stage-dmg-root bundle staging app-name)
                     (define-values (rw mount)
                       (make-rw-image! (find-executable-path "hdiutil" #f) staging volume-name))
                     (set! rw-image rw)
                     (unless (detach-dmg! (find-executable-path "hdiutil" #f) mount)
                       (error 'build-app "hdiutil detach failed; image retained at ~a" rw))
                     (set! detached? #t)
                     (when (file-exists? dmg-path)
                       (delete-file dmg-path))
                     (and (run (find-executable-path "hdiutil" #f)
                               "convert"
                               (path->string rw)
                               "-format"
                               "UDZO"
                               "-ov"
                               "-o"
                               (path->string dmg-path))
                          dmg-path))
                   (lambda ()
                     (when (and rw-image detached?)
                       (with-handlers ([exn:fail? void])
                         (delete-file rw-image)))
                     (when (directory-exists? staging)
                       (delete-directory/files staging))))]
    [else
     (display "[glaze] No macOS dmg toolchain found (create-dmg / hdiutil); " (current-error-port))
     (displayln "producing a .zip instead." (current-error-port))
     (archive-directory dist app-name "zip")]))

;; Commercial drag-to-install image: stage the volume contents (bundle,
;; /Applications link, hidden background asset), attach a read/write image
;; through /Volumes (Finder only addresses volumes there), let Finder size
;; the window and place both icons, then convert to the compressed output.
;; Stage the volume contents shared by every dmg layout: the bundle at the
;; root and the conventional /Applications drop target. Without the link a
;; plain hdiutil image has no visible install affordance.
(define (stage-dmg-root bundle staging app-name)
  (define staged-app (build-path staging (string-append app-name ".app")))
  (copy-directory/files bundle staged-app)
  (define apps-link (build-path staging "Applications"))
  (when (file-exists? apps-link)
    (delete-file apps-link))
  (make-file-or-directory-link "/Applications" apps-link)
  staging)

;; Size the read/write image from the staged payload and copy the contents
;; into the mounted volume. `hdiutil create -srcfolder` estimates the image
;; size itself and can dereference the /Applications symlink (or reserve
;; against purgeable-only free space on CI runners), failing with ENOSPC
;; despite ample df free space. An explicit -size from `du -sk` (which does
;; not follow symlinks) plus a post-attach copy is the create-dmg approach
;; and is deterministic. Returns the rw image path and its mount point.
(define (make-rw-image! hdiutil staging volume-name)
  (define du-out
    (with-output-to-string (lambda ()
                             (unless (run (find-executable-path "du" #f) "-sk" (path->string staging))
                               (error 'build-app "du failed sizing the dmg staging dir")))))
  (define kb (string->number (first (string-split du-out))))
  (unless kb
    (error 'build-app "cannot parse du output: ~a" du-out))
  (define mb (+ (quotient kb 1024) (quotient kb 10240) 64))
  (define rw-image (make-temporary-file "glaze-rw-~a.dmg"))
  ;; Own the temporary file until both attach and copy have succeeded.
  ;; A failed attach may leave a partially mounted image; retain it unless
  ;; we know no attach was attempted or have confirmed a normal detach.
  (define attach-attempted? #f)
  (define mount-path #f)
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (define safe-to-delete?
                       (or (not attach-attempted?)
                           (and mount-path
                                (with-handlers ([exn:fail? (lambda (_) #f)])
                                  (detach-dmg! hdiutil mount-path)))))
                     (if safe-to-delete?
                         (with-handlers ([exn:fail? void])
                           (delete-file rw-image))
                         (fprintf (current-error-port)
                                  "DMG cleanup incomplete; image retained at ~a\n"
                                  rw-image))
                     (raise e))])
    (define attach-output
      (with-output-to-string
       (lambda ()
         (unless (run hdiutil
                      "create"
                      "-fs"
                      "HFS+"
                      "-volname"
                      volume-name
                      "-size"
                      (format "~am" mb)
                      "-ov"
                      (path->string rw-image))
           (error 'build-app "hdiutil create failed"))
         (set! attach-attempted? #t)
         (unless (run hdiutil "attach" (path->string rw-image) "-noautoopen" "-readwrite")
           (error 'build-app "hdiutil attach failed")))))
    (define candidate
      (let* ([line (last (string-split (string-trim attach-output) "\n"))]
             [fields (string-split line "\t")])
        (string-trim (last fields))))
    (unless (and (string-prefix? candidate "/Volumes/")
                 (directory-exists? candidate))
      (error 'build-app "cannot identify mounted dmg volume: ~a" attach-output))
    (set! mount-path candidate)
    (unless (run (find-executable-path "cp" #f)
                 "-R"
                 (string-append (path->string staging) "/.")
                 (string-append mount-path "/"))
      (error 'build-app "copying staged dmg contents failed"))
    (values rw-image mount-path)))

(define (create-branded-dmg! hdiutil background bundle dmg-path app-name volume-name)
  (define staging (make-temporary-file "glaze-dmg-~a" 'directory))
  (define rw-image #f)
  (define detached? #f)
  (define script-path (build-path staging "dmg-style.applescript"))
  (dynamic-wind (lambda () #f)
                (lambda ()
                  (stage-dmg-root bundle staging app-name)
                  (make-directory* (build-path staging ".background"))
                  (copy-file background (build-path staging ".background" "background.png"))
                  (define-values (rw mount-path) (make-rw-image! hdiutil staging volume-name))
                  (set! rw-image rw)
                  (with-handlers ([exn:fail? (lambda (e)
                                               (with-handlers ([exn:fail? void])
                                                 (set! detached? (detach-dmg! hdiutil mount-path)))
                                               (unless detached?
                                                 (fprintf (current-error-port)
                                                          "DMG cleanup incomplete; image retained at ~a\n"
                                                          rw-image))
                                               (raise e))])
                    (define disk-name (last (string-split mount-path "/")))
                    (call-with-output-file script-path
                                           #:exists 'truncate/replace
                                           (lambda (out)
                                             (display (dmg-style-applescript disk-name app-name) out)))
                    (unless (run (find-executable-path "osascript" #f) (path->string script-path))
                      (error 'build-app "DMG layout script failed; see output above"))
                    (when (find-executable-path "sync" #f)
                      (run (find-executable-path "sync" #f))))
                  (unless (detach-dmg! hdiutil mount-path)
                    (error 'build-app "hdiutil detach failed; image retained at ~a" rw-image))
                  (set! detached? #t)
                  (when (file-exists? dmg-path)
                    (delete-file dmg-path))
                  (unless (run hdiutil
                               "convert"
                               (path->string rw-image)
                               "-format"
                               "UDZO"
                               "-ov"
                               "-o"
                               (path->string dmg-path))
                    (error 'build-app "hdiutil convert failed"))
                  dmg-path)
                (lambda ()
                  (when (and rw-image detached?)
                    (with-handlers ([exn:fail? void])
                      (delete-file rw-image)))
                  (when (directory-exists? staging)
                    (delete-directory/files staging)))))
