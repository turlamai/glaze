#lang racket/base

(require json
         net/base64
         rackunit
         racket/file
         racket/port
         glaze/signing
         glaze/update)

(check-true (semver<? "1.2.3-alpha.1" "1.2.3"))
(check-true (semver=? "1.2.3+first" "1.2.3+second"))
(check-false (semver? "01.2.3"))
(check-false (semver? "1.2.3-beta.01"))
(check-true (channel-accepts-version? 'stable "1.0.0"))
(check-false (channel-accepts-version? 'stable "1.0.0-beta.1"))
(check-true (channel-accepts-version? 'beta "1.0.0-beta.1"))
(check-true (semver<? "1.0.0-10" "1.0.0-1e2"))
(check-true (semver<? "1.0.0-1e2" "1.0.0-2e1"))
(check-true (semver<? "1.0.0-1" "1.0.0-1i"))
(check-true (channel-accepts-version? 'stable "1.0.0+beta.1"))
(check-false (channel-accepts-version? 'beta "1.0.0-alpha+beta.1"))
(check-true (channel-accepts-version? 'beta "1.0.0-alpha.BETA-2"))
(check-true (channel-accepts-version? 'dev "1.0.0-1i"))
(check-exn exn:fail:contract? (lambda () (channel-accepts-version? 'dev "1.0")))

;; Reject insecure or ambiguous endpoints before opening a connection.
(for ([url (in-list '("http://example.invalid/feed" "https://user@example.invalid/feed"
                                                    "https:///feed"
                                                    "relative/feed"))])
  (check-exn exn:fail:contract? (lambda () (fetch-update-manifest url #f))))

(define work (make-temporary-file "glaze-update-~a" 'directory))
(define artifact-file (build-path work "app.bin"))
(define target-file (build-path work "installed.bin"))
(define private-key (build-path work "private.pem"))
(define public-key (build-path work "public.pem"))

(dynamic-wind
 void
 (lambda ()
   (call-with-output-file artifact-file
                          #:exists 'truncate/replace
                          #:mode 'binary
                          (lambda (output) (write-bytes #"test" output)))
   ;; SHA-256 must be available even when no OpenSSL 3 executable is installed.
   ;; Anchor it to an independent published digest, not just a round trip.
   (check-equal? (sha256-file artifact-file)
                 "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08")
   (check-equal? (sha256-string #"test")
                 "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08")
   (define artifact
     (update-artifact 'windows
                      'x64
                      "https://updates.example/app.msi"
                      (sha256-file artifact-file)
                      4
                      'msi
                      '("/quiet")
                      #f
                      'app))
   (define manifest
     (update-manifest "dev.glaze.test"
                      "1.2.0"
                      12
                      'stable
                      "2026-10-01T00:00:00Z"
                      "1.0.0"
                      "1.1.0"
                      #t
                      100
                      (list artifact)))

   (define roundtrip (payload-bytes->update-manifest (update-manifest->payload-bytes manifest)))
   (check-equal? roundtrip manifest)

   (define config
     (updater-config "dev.glaze.test"
                     "1.1.0"
                     'stable
                     'windows
                     'x64
                     public-key
                     "release-2026"
                     0
                     (* 1024 1024)))
   (define candidate (select-update config manifest))
   (check-true (update-candidate? candidate))
   ;; A known installation format must not fall back to another format.
   (define portable (struct-copy update-artifact artifact [installer 'zip]))
   (define wrong-arch (struct-copy update-artifact artifact [architecture 'arm64]))
   (define multi
     (struct-copy update-manifest manifest [artifacts (list portable wrong-arch artifact)]))
   (define multi-roundtrip (payload-bytes->update-manifest (update-manifest->payload-bytes multi)))
   (check-equal? multi-roundtrip multi)
   (check-equal? (update-candidate-artifact (select-update config multi-roundtrip #:installer 'msi))
                 artifact)
   (check-exn #rx"ambiguous artifact selection" (lambda () (select-update config multi)))
   (check-exn
    #rx"ambiguous artifact selection"
    (lambda ()
      (select-update
       config
       (struct-copy update-manifest multi [artifacts (reverse (update-manifest-artifacts multi))]))))
   (check-equal? (update-candidate-artifact (select-update config multi #:installer 'msi)) artifact)
   (check-equal? (update-candidate-artifact (select-update config multi #:installer 'zip)) portable)
   (check-false (select-update config multi #:installer 'nsis))
   (check-false (select-update config
                               (struct-copy update-manifest manifest [artifacts (list wrong-arch)])
                               #:installer 'msi))
   (check-false
    (select-update config (struct-copy update-manifest multi [rollout 0]) #:installer 'msi))
   (check-exn exn:fail:contract? (lambda () (select-update config multi #:installer "msi")))
   (check-false (select-update (struct-copy updater-config config [current-version "1.2.0"])
                               manifest))
   (check-false (select-update (struct-copy updater-config config [rollout-bucket 75])
                               (struct-copy update-manifest manifest [rollout 50])))
   (check-exn #rx"identity mismatch"
              (lambda ()
                (select-update (struct-copy updater-config config [application-id "other.app"])
                               manifest)))

   (check-equal? (verify-update-artifact! candidate artifact-file) artifact-file)
   (call-with-output-file artifact-file
                          #:exists 'append
                          #:mode 'binary
                          (lambda (output) (write-byte 0 output)))
   (check-exn #rx"size does not match" (lambda () (verify-update-artifact! candidate artifact-file)))
   (call-with-output-file artifact-file
                          #:exists 'truncate/replace
                          #:mode 'binary
                          (lambda (output) (write-bytes #"test" output)))

   ;; The exact payload bytes are signed, and key-id pinning rejects a valid
   ;; signature made for an unexpected release key. Signing needs the
   ;; OpenSSL 3 CLI; environments without it (package-build sandboxes) skip
   ;; the signature leg instead of failing.
   (when (openssl-available?)
     (signing-keygen #:private-key private-key #:public-key public-key)
     (define signed-output (open-output-bytes))
     (write-signed-update-manifest manifest private-key "release-2026" signed-output)
     (define signed-bytes (get-output-bytes signed-output))
     (define verified
       (verify-signed-update-manifest (open-input-bytes signed-bytes)
                                      public-key
                                      #:key-id "release-2026"))
     (check-equal? (update-manifest-version verified) "1.2.0")
     (check-exn #rx"unexpected key"
                (lambda ()
                  (verify-signed-update-manifest (open-input-bytes signed-bytes)
                                                 public-key
                                                 #:key-id "wrong-key")))

     ;; Malformed, unauthenticated payloads must fail at the trust boundary,
     ;; not inside the manifest JSON parser. Preserve the public reader's
     ;; original inspection behavior and four return values.
     (define-values (inspected raw kid signature)
       (read-signed-update-manifest (open-input-bytes signed-bytes)))
     (check-equal? inspected manifest)
     (check-equal? raw (update-manifest->payload-bytes manifest))
     (check-equal? kid "release-2026")
     (check-true (string? signature))
     (define original-wrapper (read-json (open-input-bytes signed-bytes)))
     (define malformed-wrapper
       (hash-set original-wrapper 'payload (bytes->string/utf-8 (base64-encode #"not JSON" #""))))
     (define malformed-output (open-output-bytes))
     (write-json malformed-wrapper malformed-output)
     (define malformed-bytes (get-output-bytes malformed-output))
     (check-exn #rx"signature verification failed"
                (lambda ()
                  (verify-signed-update-manifest (open-input-bytes malformed-bytes) public-key)))
     (check-exn #rx"unexpected key"
                (lambda ()
                  (verify-signed-update-manifest (open-input-bytes malformed-bytes)
                                                 public-key
                                                 #:key-id "wrong-key")))
     (check-exn exn:fail?
                (lambda () (read-signed-update-manifest (open-input-bytes malformed-bytes))))

     ;; A modified payload remains valid JSON but cannot retain the signature.
     (define wrapper (read-json (open-input-bytes signed-bytes)))
     (define payload (base64-decode (string->bytes/utf-8 (hash-ref wrapper 'payload))))
     (define tampered-wrapper
       (hash-set wrapper
                 'payload
                 (bytes->string/utf-8 (base64-encode (bytes-append payload #" ") #""))))
     (define tampered-output (open-output-bytes))
     (write-json tampered-wrapper tampered-output)
     (check-exn #rx"signature verification failed"
                (lambda ()
                  (verify-signed-update-manifest (open-input-bytes (get-output-bytes tampered-output))
                                                 public-key))))

   ;; Portable replacement keeps a rollback copy and installs atomically.
   (call-with-output-file target-file
                          #:exists 'truncate/replace
                          #:mode 'binary
                          (lambda (output) (write-bytes #"old" output)))
   (execute-install-plan! (make-replace-install-plan candidate artifact-file target-file))
   (check-equal? (file->bytes target-file) #"test")
   (check-equal? (file->bytes (path-add-extension target-file #".rollback")) #"old")

   ;; The same plan replaces a directory (a macOS .app is a directory), and
   ;; rollback restores the previous tree when restart fails.
   (define (write-text path text)
     (make-parent-directory* path)
     (call-with-output-file path #:exists 'truncate/replace (lambda (out) (display text out))))
   (define new-bundle (build-path work "bundle-new"))
   (define installed-bundle (build-path work "bundle-installed"))
   (write-text (build-path new-bundle "Contents" "new.txt") "new")
   (write-text (build-path installed-bundle "Contents" "old.txt") "old")
   (execute-install-plan! (make-replace-install-plan candidate new-bundle installed-bundle))
   (check-true (file-exists? (build-path installed-bundle "Contents" "new.txt"))
               "directory install copies the new tree")
   (check-false (file-exists? (build-path installed-bundle "Contents" "old.txt"))
                "directory install replaces the old tree")
   (check-true (file-exists? (build-path work "bundle-installed.rollback" "Contents" "old.txt"))
               "directory rollback keeps the previous tree")

   (define current-bundle (build-path work "bundle-current"))
   (write-text (build-path current-bundle "Contents" "current.txt") "current")
   (define failing-dir-plan
     (make-replace-install-plan candidate
                                new-bundle
                                current-bundle
                                #:restart (lambda () (error 'restart "boom"))))
   (check-exn #rx"boom" (lambda () (execute-install-plan! failing-dir-plan)))
   (check-true (file-exists? (build-path current-bundle "Contents" "current.txt"))
               "failed restart restores the current directory")
   (check-false (file-exists? (build-path current-bundle "Contents" "new.txt"))
                "failed restart removes the partial new tree")

   (define rolled-back? #f)
   (define failing-plan
     (make-install-plan candidate
                        artifact-file
                        #:install (lambda (_) (error 'installer "failed"))
                        #:rollback (lambda () (set! rolled-back? #t))))
   (check-exn #rx"failed" (lambda () (execute-install-plan! failing-plan)))
   (check-true rolled-back?))
 (lambda ()
   (when (directory-exists? work)
     (delete-directory/files work))))
