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
                     #f))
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

  ;; Trust only the test CA for this process.
  (putenv "SSL_CERT_FILE" (path->string ca-pem))
  (putenv "SSL_CERT_DIR" (path->string work))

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
     (define fetched
       (fetch-update-manifest (format "https://localhost:~a/manifest.json" port)
                              public-key
                              #:key-id "release-2026"))
     (define candidate (select-update config fetched))
     (check-true (update-candidate? candidate) "the HTTPS manifest selects N+1")

     (define downloaded (build-path work "downloaded.tar.gz"))
     (define progress-counts '())
     (check-equal? (download-update config candidate downloaded
                                    #:progress (lambda (n)
                                                 (set! progress-counts (cons n progress-counts))))
                   downloaded)
     (check-equal? (car progress-counts) (file-size archive))
     (check-exn #rx"stop download"
                (lambda ()
                  (download-update config candidate (build-path work "interrupted.tar.gz")
                                   #:progress (lambda (_) (error 'test "stop download")))))
     (check-false (file-exists? (build-path work "interrupted.tar.gz")))
     (check-false
      (for/or ([p (in-list (directory-list work))])
        (string-suffix? (path->string p) ".partial")))
     (check-equal? (file-size downloaded) (file-size archive))

     ;; Managed state publishes a verified destination only after the hook.
     (define hook-count 0)
     (define managed
       (make-managed-updater config
                             (format "https://localhost:~a/manifest.json" port)
                             (lambda (_) (build-path work "managed.tar.gz"))
                             #:after-download
                             (lambda (path selected)
                               (check-true (update-candidate? selected))
                               (check-equal? (sha256-file path) (update-artifact-sha256 artifact))
                               (set! hook-count (add1 hook-count))
                               path)))
     (check-equal? (hash-ref (managed-updater-state managed) 'phase) "idle")
     (check-exn #rx"no authenticated update candidate"
                (lambda () (managed-updater-download! managed)))
     (check-true (update-candidate? (managed-updater-check! managed)))
     (check-equal? (hash-ref (managed-updater-state managed) 'phase) "available")
     (check-equal? (managed-updater-download! managed) (build-path work "managed.tar.gz"))
     (check-equal? hook-count 1)
     (check-equal? (hash-ref (managed-updater-state managed) 'phase) "downloaded")
     (check-equal? (hash-ref (managed-updater-state managed) 'percent) 100)
     (define wrong-key-config (struct-copy updater-config config [expected-key-id "wrong-key"]))
     (define wrong-key-updater
       (make-managed-updater wrong-key-config
                             (format "https://localhost:~a/manifest.json" port)
                             (lambda (_) (error 'test "destination must not be called"))))
     (check-exn #rx"unexpected key" (lambda () (managed-updater-check! wrong-key-updater)))
     (check-equal? (hash-ref (managed-updater-state wrong-key-updater) 'phase) "error")
     (check-exn #rx"no authenticated update candidate"
                (lambda () (managed-updater-download! wrong-key-updater)))

     ;; Corrupting the served bytes must fail the digest check.
     (define bytes (file->bytes archive))
     (bytes-set! bytes 10 (bitwise-xor 255 (bytes-ref bytes 10)))
     (call-with-output-file archive (lambda (out) (write-bytes bytes out)) #:exists 'truncate/replace)
     (check-exn #rx"download SHA-256 does not match"
                (lambda () (download-update config candidate (build-path work "bad.tar.gz"))))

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
