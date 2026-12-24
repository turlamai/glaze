#lang racket/base

;; The release kit a fresh `raco glaze init` writes must be complete, must
;; pass its own gate, and its signing scripts must pair with the pinned key.

(require rackunit
         racket/file
         racket/port
         racket/runtime-path
         racket/string
         racket/system)

(define-runtime-path init "../glaze-cli/private/init.rkt")
(define-runtime-path kit "../glaze-cli/private/release-kit.rkt")
(define init-project (dynamic-require init 'init-project))
(define release-kit-files (dynamic-require kit 'release-kit-files))
(define release-gate-report (dynamic-require kit 'release-gate-report))

(define bash (find-executable-path "bash"))
(define openssl-3?
  (with-handlers ([exn:fail? (lambda (_) #f)])
    (define openssl (or (getenv "GLAZE_OPENSSL") (find-executable-path "openssl")))
    (and openssl
         (regexp-match? #rx"OpenSSL 3"
                        (with-output-to-string (lambda () (system* openssl "version")))))))

(define (status report id)
  (cadr (for/first ([finding (in-list report)]
                    #:when (equal? (car finding) id))
          finding)))

(define root (make-temporary-file "glaze-release-kit-~a" 'directory))
(dynamic-wind
 void
 (lambda ()
   (define project (build-path root "KitDemo"))
   (parameterize ([current-directory root])
     (parameterize ([current-output-port (open-output-nowhere)])
       (init-project "KitDemo")))

   ;; Every kit file exists, executable scripts carry the executable bit.
   (for ([file (in-list (release-kit-files))])
     (check-true (file-exists? (build-path project file)) file))
   (for ([script (in-list '("scripts/update-keys.sh" "scripts/make-update-manifest.sh"))])
     (check-true
      (and (memq (quote execute) (file-or-directory-permissions (build-path project script))) #t)))

   ;; The workflows are the real ones: signing secret, manifest script, gates.
   (define release-yml (file->string (build-path project ".github/workflows/release.yml")))
   (define ci-yml (file->string (build-path project ".github/workflows/ci.yml")))
   (check-true (regexp-match? #rx"UPDATE_ED25519_PRIVATE_KEY" release-yml))
   (check-true (regexp-match? #rx"make-update-manifest\\.sh" release-yml))
   (check-true (regexp-match? #rx"--draft" release-yml))
   (check-true (regexp-match? #rx"check-release-version" ci-yml))
   (check-true (regexp-match? #rx"tests/update-test\\.rkt" ci-yml))
   (check-true (regexp-match? #rx"doctor --release" ci-yml))

   ;; The version carriers agree, so the preflight passes out of the box.
   (define preflight
     (parameterize ([current-directory project])
       (with-output-to-string
        (lambda ()
          (with-handlers ([exn:fail? (lambda (e) (eprintf "~a\n" (exn-message e)))])
            ((dynamic-require 'glaze-cli/private/release-version 'release-version-command)
             (list "--carrier" "VERSION")))))))
   (check-true (regexp-match? #rx"OK: release version metadata is aligned" preflight) preflight)

   ;; A fresh scaffold: kit complete, trust root not pinned yet (skip).
   (define fresh (release-gate-report project))
   (check-equal? (status fresh "release kit is complete") "pass")
   (check-equal? (status fresh "update trust root is configured") "skip")

   ;; The generated updater client refuses to run before the pin.
   (define update-module-path
     (parameterize ([current-directory project])
       (path->complete-path (build-path project "app/update.rkt"))))
   (define trust-root-configured? (dynamic-require update-module-path (quote trust-root-configured?)))
   (check-false (trust-root-configured?))

   ;; Removing a kit file fails the structural check.
   (define removed (build-path project "scripts/update-keys.sh"))
   (define removed-content (file->bytes removed))
   (delete-file removed)
   (check-equal? (status (release-gate-report project) "release kit is complete") "fail")
   (call-with-output-file removed
                          #:exists 'truncate/replace
                          (lambda (out) (write-bytes removed-content out)))

   ;; The generated trust-root test passes on its own.
   (define test-run
     (parameterize ([current-directory project])
       (with-output-to-string
        (lambda () (system* (find-executable-path "raco") "test" "tests/update-test.rkt")))))
   (check-false (regexp-match? #rx"test raised an exception|[0-9]+ tests failed" test-run) test-run)

   (when openssl-3?
     ;; End to end: the key script pins a key, the manifest script signs with
     ;; it, and a foreign key is refused without writing a manifest.
     (define scratch (make-temporary-file "glaze-kit-sign-~a" 'directory))
     (dynamic-wind
      void
      (lambda ()
        (putenv "GLAZE_UPDATE_KEY_ID" "KitDemo-2026-01")
        (parameterize ([current-directory project])
          (putenv "TMPDIR" (path->string scratch))
          (unless (system* bash "scripts/update-keys.sh" "KitDemo-2026-01")
            (error "update-keys.sh failed")))
        (define cfg (call-with-input-file (build-path project "shared/update.rktd") read))
        (check-equal? (hash-ref cfg 'key-id) "KitDemo-2026-01")
        (check-true (file-exists? (build-path project "shared/update-public.pem")))
        ;; Pinned but no feed yet: partial, so the gate fails.
        (check-equal? (status (release-gate-report project) "update trust root is configured") "fail")
        (define rktd (build-path project "shared/update.rktd"))
        (call-with-output-file
         rktd
         #:exists 'truncate/replace
         (lambda (out)
           (write (hash-set
                   cfg
                   'feed-url
                   "https://github.com/example/kitdemo/releases/latest/download/update-manifest.json")
                  out)))
        (check-equal? (status (release-gate-report project) "update trust root is configured") "pass")
        (define dist (build-path scratch "dist"))
        (make-directory* dist)
        (for ([artifact (in-list '("macos-arm64.zip" "macos-x64.zip"
                                                     "windows-x64.zip"
                                                     "windows-x64.msi"
                                                     "linux-x64.tar.gz"))])
          (call-with-output-file (build-path dist (format "kitdemo-0.1.0-~a" artifact))
                                 (lambda (out) (displayln "stub" out))))
        (define key (build-path scratch "KitDemo-update-keys" "private.pem"))
        (define (manifest! pem)
          (putenv "GITHUB_REPOSITORY" "example/kitdemo")
          (parameterize ([current-directory project])
            (system* bash
                     "scripts/make-update-manifest.sh"
                     "v0.1.0"
                     (path->string dist)
                     (path->string pem))))
        (check-true (manifest! key) "the paired key must sign the feed")
        (check-true (file-exists? (build-path dist "update-manifest.json")))
        (define verified
          (parameterize ([current-directory project])
            (with-output-to-string (lambda ()
                                     (system* (find-executable-path "raco")
                                              "glaze"
                                              "manifest-verify"
                                              "--manifest"
                                              (path->string (build-path dist "update-manifest.json"))
                                              "--pub"
                                              "shared/update-public.pem"
                                              "--key-id"
                                              "KitDemo-2026-01")))))
        (check-true (regexp-match? #rx"VALID" verified) verified)
        (delete-file (build-path dist "update-manifest.json"))
        (define foreign (build-path scratch "foreign.pem"))
        (unless (system* (or (getenv "GLAZE_OPENSSL") (find-executable-path "openssl"))
                         "genpkey"
                         "-algorithm"
                         "ed25519"
                         "-out"
                         (path->string foreign))
          (error "foreign key generation failed"))
        (check-false (manifest! foreign) "a foreign key must be refused")
        (check-false (file-exists? (build-path dist "update-manifest.json"))))
      (lambda () (delete-directory/files scratch))))

   ;; Opting out leaves only the in-app update client out of the scaffold.
   (define plain (build-path root "PlainDemo"))
   (parameterize ([current-directory root])
     (parameterize ([current-output-port (open-output-nowhere)])
       (init-project "PlainDemo" #:updates? #f)))
   (check-false (file-exists? (build-path plain "app/update.rkt")))
   (check-false (file-exists? (build-path plain "shared/update.rktd")))
   (check-true (file-exists? (build-path plain ".github/workflows/release.yml")))
   (define plain-report (release-gate-report plain))
   (check-equal? (status plain-report "release kit is complete") "pass")
   (check-equal? (status plain-report "update trust root is configured") "skip"))
 (lambda () (delete-directory/files root)))
