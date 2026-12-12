#lang racket/base

;; Live HTTPS update download: a local CA and TLS server serve a signed
;; manifest and artifact; the client selects, verifies, downloads and applies
;; N+1. Skips when this host cannot sign Ed25519 (macOS LibreSSL) or lacks
;; openssl.

(require racket/file
         racket/path
         racket/port
         racket/string
         racket/system
         racket/tcp
         rackunit
         glaze/signing
         glaze/managed-update
         glaze/update)

(define work (make-temporary-file "glaze-https-update-~a" 'directory))
(define (write-text path text)
  (make-parent-directory* path)
  (call-with-output-file path #:exists 'truncate/replace (lambda (out) (display text out))))
(define (run! path . args)
  (unless (apply system* path args)
    (error 'update-download-flow "command failed: ~a ~a" path args)))
(define (cleanup!)
  (when (directory-exists? work)
    (delete-directory/files work)))

(define (main)
  (define openssl (and (openssl-available?) (find-executable-path "openssl" #f)))
  (unless openssl
    (displayln "HTTPS update flow skipped: OpenSSL 3 is unavailable")
    (cleanup!)
    (exit 0))
  (when (eq? (system-type 'os) 'windows)
    ;; OpenSSL's -WWW mode truncates binary files on Windows; use a real
    ;; HTTPS client test on Unix instead of silently testing a text row.
    (displayln "HTTPS update flow skipped on Windows: s_server -WWW is text-only")
    (cleanup!)
    (exit 0))
  (define ca-key (build-path work "ca.key"))
  (define ca-pem (build-path work "ca.pem"))
  (define server-key (build-path work "server.key"))
  (define server-csr (build-path work "server.csr"))
  (define server-pem (build-path work "server.pem"))
  (define ext (build-path work "san.cnf"))
  (write-text ext "subjectAltName=DNS:localhost,IP:127.0.0.1\n")
  (run! openssl
        "req"
        "-x509"
        "-newkey"
        "rsa:2048"
        "-nodes"
        "-keyout"
        (path->string ca-key)
        "-out"
        (path->string ca-pem)
        "-subj"
        "/CN=Glaze Test CA"
        "-days"
        "1")
  (run! openssl
        "req"
        "-newkey"
        "rsa:2048"
        "-nodes"
        "-keyout"
        (path->string server-key)
        "-out"
        (path->string server-csr)
        "-subj"
        "/CN=localhost")
  (run! openssl
        "x509"
        "-req"
        "-in"
        (path->string server-csr)
        "-CA"
        (path->string ca-pem)
        "-CAkey"
        (path->string ca-key)
        "-CAcreateserial"
        "-out"
        (path->string server-pem)
        "-days"
        "1"
        "-extfile"
        (path->string ext))

  (define v1 (build-path work "v1"))
  (define v2 (build-path work "v2"))
  (write-text (build-path v1 "Contents" "version.txt") "1.0.0")
  (write-text (build-path v2 "Contents" "version.txt") "2.0.0")
  (define archive (build-path work "app.tar.gz"))
  (parameterize ([current-directory work])
    (run! (find-executable-path "tar" #f) "-czf" "app.tar.gz" "-C" "v2" "."))

  ;; Ask the OS for an available port instead of guessing one that may
  ;; already be occupied by another CI process. Release it before OpenSSL
  ;; binds; the small intervening bind race is still possible.
  (define listener (tcp-listen 0 4 #t "127.0.0.1"))
  (define-values (_host port _remote-host _remote-port) (tcp-addresses listener #t))
  (tcp-close listener)

  (define private-key (build-path work "private.pem"))
  (define public-key (build-path work "public.pem"))
  (signing-keygen #:private-key private-key #:public-key public-key)

  (define artifact
    (update-artifact 'windows
                     'x64
                     (format "https://localhost:~a/app.tar.gz" port)
                     (sha256-file archive)
                     (file-size archive)
                     'tar.gz
                     '()
                     #f
                     'app))
  (define manifest
    (update-manifest "dev.glaze.test"
                     "2.0.0"
                     20
                     'stable
                     "2026-11-05T00:00:00Z"
                     "1.0.0"
                     "1.0.0"
                     #t
                     100
                     (list artifact)))
  (call-with-output-file (build-path work "manifest.json")
                         (lambda (out)
                           (write-signed-update-manifest manifest private-key "release-2026" out))
                         #:exists 'truncate/replace)

  (define-values (proc proc-in proc-out proc-err)
    (parameterize ([current-directory work])
      (subprocess #f
                  #f
                  #f
                  openssl
                  "s_server"
                  "-quiet"
                  "-WWW"
                  "-accept"
                  (number->string port)
                  "-cert"
                  (path->string server-pem)
                  "-key"
                  (path->string server-key))))
  (dynamic-wind
   void
   (lambda ()
     (define (startup-error reason)
       (subprocess-kill proc #t)
       (subprocess-wait proc)
       (error 'update-download-flow
              "TLS server ~a (port ~a): ~a"
              reason
              port
              (port->string proc-err)))
     (let loop ([tries 150])
       (unless (eq? (subprocess-status proc) 'running)
         (startup-error "exited before readiness"))
       (unless (with-handlers ([exn:fail? (lambda (_) #f)])
                 (define-values (in out) (tcp-connect "127.0.0.1" port))
                 (close-input-port in)
                 (close-output-port out)
                 #t)
         (when (zero? tries)
           (startup-error "did not start"))
         (sleep 0.1)
         (loop (sub1 tries))))

     (define config
       (updater-config "dev.glaze.test"
                       "1.0.0"
                       'stable
                       'windows
                       'x64
                       public-key
                       "release-2026"
                       0
                       (* 1024 1024)))
     (define manifest-url (format "https://localhost:~a/manifest.json" port))
     (define fetched
       (fetch-update-manifest manifest-url
                              public-key
                              #:key-id "release-2026"
                              #:trusted-ca-file ca-pem))
     (check-equal? fetched manifest)
     (check-exn #rx"unexpected key"
                (lambda ()
                  (fetch-update-manifest manifest-url
                                         public-key
                                         #:key-id "wrong-key"
                                         #:trusted-ca-file ca-pem)))
     (check-exn
      #rx"byte limit"
      (lambda ()
        (fetch-update-manifest manifest-url public-key #:maximum-bytes 1 #:trusted-ca-file ca-pem)))
     (define manifest-cancel (make-semaphore 1))
     (check-exn #rx"cancelled"
                (lambda ()
                  (fetch-update-manifest manifest-url
                                         public-key
                                         #:cancel-evt (semaphore-peek-evt manifest-cancel)
                                         #:trusted-ca-file ca-pem)))
     (define candidate (select-update config fetched))
     (check-true (update-candidate? candidate) "the HTTPS manifest selects N+1")

     (define downloaded (build-path work "downloaded.tar.gz"))
     (define progress '())
     (check-equal? (download-update config
                                    candidate
                                    downloaded
                                    #:trusted-ca-file ca-pem
                                    #:progress (lambda (n) (set! progress (cons n progress))))
                   downloaded)
     (check-equal? (file-size downloaded) (file-size archive))
     (check-equal? (car progress) (file-size archive))
     (check-equal? (car (reverse progress)) 0)

     ;; Cancel while transferring; retain the previously verified destination.
     (define cancel (make-semaphore 0))
     (define original (file->bytes downloaded))
     (check-exn #rx"cancelled"
                (lambda ()
                  (download-update config
                                   candidate
                                   downloaded
                                   #:trusted-ca-file ca-pem
                                   #:cancel-evt (semaphore-peek-evt cancel)
                                   #:progress (lambda (_) (semaphore-post cancel)))))
     (check-equal? (file->bytes downloaded) original)
     (check-exn #rx"progress failed"
                (lambda ()
                  (download-update config
                                   candidate
                                   downloaded
                                   #:trusted-ca-file ca-pem
                                   #:progress (lambda (_) (error 'test "progress failed")))))
     (check-equal? (file->bytes downloaded) original)
     (check-false (for/or ([entry (in-list (directory-list work))])
                    (regexp-match? #rx"^waybill-download-" (path->string entry))))

     ;; Exercise the production controller, not its headless test seams:
     ;; real signed metadata, real TLS, real artifact publication.
     (define managed-path (build-path work "managed.tar.gz"))
     (define updater
       (make-managed-updater config
                             manifest-url
                             managed-path
                             #:installer 'tar.gz
                             #:trusted-ca-file ca-pem))
     (managed-updater-start-check! updater)
     (check-true (managed-updater-wait updater 40))
     (check-equal? (hash-ref (managed-updater-state updater) 'phase) "available")
     (managed-updater-start-download! updater)
     (check-true (managed-updater-wait updater 40))
     (define managed-state (managed-updater-state updater))
     (check-equal? (hash-ref managed-state 'phase) "downloaded")
     (check-equal? (hash-ref managed-state 'percent) 100)
     (check-equal? (hash-ref managed-state 'downloadedPath) (path->string managed-path))
     (check-equal? (file->bytes managed-path) original)

     ;; Corrupting the served bytes must fail the digest check.
     (define bytes (file->bytes archive))
     (bytes-set! bytes 10 (bitwise-xor 255 (bytes-ref bytes 10)))
     (call-with-output-file archive (lambda (out) (write-bytes bytes out)) #:exists 'truncate/replace)
     (check-exn
      #rx"download SHA-256 does not match"
      (lambda ()
        (download-update config candidate (build-path work "bad.tar.gz") #:trusted-ca-file ca-pem)))
     (check-false (file-exists? (build-path work "bad.tar.gz")))

     ;; A corrupt retry must not overwrite the already verified artifact.
     (managed-updater-start-download! updater)
     (check-true (managed-updater-wait updater 40))
     (check-equal? (hash-ref (managed-updater-state updater) 'phase) "error")
     (check-false (hash-ref (managed-updater-state updater) 'downloadedPath))
     (check-equal? (file->bytes managed-path) original)

     ;; Install the verified copy (download-update verified it).
     (define extract (build-path work "extract"))
     (make-directory* extract)
     (parameterize ([current-directory work])
       (run! (find-executable-path "tar" #f) "-xzf" "downloaded.tar.gz" "-C" "extract"))
     (execute-install-plan! (make-replace-install-plan candidate extract v1))
     (check-equal? (file->string (build-path v1 "Contents" "version.txt")) "2.0.0"))
   (lambda ()
     (with-handlers ([exn:fail? void])
       (subprocess-kill proc #t)
       (subprocess-wait proc))
     (close-input-port proc-in)
     (close-output-port proc-out)
     (close-input-port proc-err))))

(dynamic-wind void main cleanup!)
