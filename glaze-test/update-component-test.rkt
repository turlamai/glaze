#lang racket/base

;; The 1.0 artifact model requires an explicit app, CLI or tool component.
(require json
         net/base64
         racket/file
         racket/port
         rackunit
         glaze/signing
         glaze/update
         glaze/managed-update
         (submod glaze/managed-update test-support))

(define config
  (updater-config "dev.glaze.component" "1.0.0" 'stable 'windows 'x64 #f "release" 0 1024))
(define app-artifact
  (update-artifact 'windows
                   'x64
                   "https://example.invalid/app.zip"
                   (make-string 64 #\a)
                   10
                   'zip
                   '()
                   #f
                   'app))
(define manifest
  (update-manifest "dev.glaze.component"
                   "2.0.0"
                   2
                   'stable
                   "2026-12-11T00:00:00Z"
                   "1.0.0"
                   #f
                   #t
                   100
                   (list app-artifact)))
(define payload (read-json (open-input-bytes (update-manifest->payload-bytes manifest))))
(define base (hash-remove (car (hash-ref payload 'artifacts)) 'signature))
(define (tag component url)
  (hash-set (hash-set base 'component component) 'url url))
(define cli-url "https://example.invalid/cli.zip")
(define app-url "https://example.invalid/app.zip")
(define cli (tag "cli" cli-url))
(define app (tag "app" app-url))
(define (encode artifacts)
  (define out (open-output-bytes))
  (write-json (hash-set payload 'artifacts artifacts) out)
  (get-output-bytes out))
(define raw (encode (list cli app)))
(define tagged (payload-bytes->update-manifest raw))
(define (selected-url m component)
  (define c (select-update config m #:installer 'zip #:component component))
  (and c (update-artifact-url (update-candidate-artifact c))))

(check-equal? (selected-url tagged 'app) app-url)
(check-equal? (selected-url tagged 'cli) cli-url)
(check-false (selected-url tagged 'tool))
(check-equal? (update-artifact-url (update-candidate-artifact (select-update config tagged))) app-url)
(check-false (select-update config tagged #:component 'app #:installer 'msi))
(check-equal? (selected-url manifest 'app) (update-artifact-url app-artifact))
(check-false (selected-url manifest 'cli))
(check-equal? (update-artifact-component (car (update-manifest-artifacts tagged))) 'cli)
(check-false (update-artifact-signature (car (update-manifest-artifacts tagged))))
(check-equal? (payload-bytes->update-manifest (update-manifest->payload-bytes tagged)) tagged)
(check-exn exn:fail?
           (lambda () (payload-bytes->update-manifest (encode (list (tag "unknown" app-url))))))
(check-exn exn:fail? (lambda () (payload-bytes->update-manifest (encode (list (tag #t app-url))))))
(check-exn exn:fail?
           (lambda () (payload-bytes->update-manifest (encode (list (hash-remove app 'component))))))
(check-exn exn:fail? (lambda () (payload-bytes->update-manifest (encode (list (tag 'null app-url))))))
(check-exn #rx"duplicate artifact identity"
           (lambda () (payload-bytes->update-manifest (encode (list app (tag "app" cli-url))))))
(check-exn exn:fail:contract? (lambda () (select-update config tagged #:component "app")))

;; Verify the exact signed payload bytes, not a reserialized manifest.
(when (openssl-available?)
  (define work (make-temporary-file "glaze-component-~a" 'directory))
  (dynamic-wind void
                (lambda ()
                  (define private-key (build-path work "private.pem"))
                  (define public-key (build-path work "public.pem"))
                  (signing-keygen #:private-key private-key #:public-key public-key)
                  (define envelope (open-output-bytes))
                  (write-json (hasheq 'schema
                                      1
                                      'payload
                                      (bytes->string/utf-8 (base64-encode raw #""))
                                      'signature
                                      (hasheq 'algorithm
                                              "ed25519"
                                              'key_id
                                              "release"
                                              'value
                                              (sign-bytes raw #:private-key private-key)))
                              envelope)
                  (define verified
                    (verify-signed-update-manifest (open-input-bytes (get-output-bytes envelope))
                                                   public-key
                                                   #:key-id "release"))
                  (check-equal? (selected-url verified 'app) app-url))
                (lambda () (delete-directory/files work))))

(test-case "managed controller selects only the requested component"
  (define u
    (make-managed-updater config
                          "https://example.invalid/feed"
                          "app.zip"
                          #:component 'app
                          #:installer 'zip))
  (parameterize ([current-fetch (make-keyword-procedure (lambda (_k _v . _args) tagged))]
                 [current-download
                  (make-keyword-procedure
                   (lambda (_k _v _config candidate path)
                     (check-equal? (update-artifact-url (update-candidate-artifact candidate))
                                   app-url)
                     path))])
    (managed-updater-start-check! u)
    (check-true (managed-updater-wait u 5))
    (check-equal? (hash-ref (managed-updater-state u) 'phase) "available")
    (managed-updater-start-download! u)
    (check-true (managed-updater-wait u 5))
    (check-equal? (hash-ref (managed-updater-state u) 'phase) "downloaded")))
