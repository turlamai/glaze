#lang racket/base

(require rackunit
         glaze/managed-update
         glaze/update
         (submod glaze/managed-update test-support))

(define config (updater-config "dev.glaze.test" "1.0.0" 'stable 'windows 'x64 #f "release" 0 1024))
(define artifact
  (update-artifact 'windows
                   'x64
                   "https://example.invalid/app.zip"
                   (make-string 64 #\a)
                   100
                   'zip
                   '()
                   #f
                   'app))
(define manifest
  (update-manifest "dev.glaze.test"
                   "2.0.0"
                   2
                   'stable
                   "2026-12-10T00:00:00Z"
                   "1.0.0"
                   #f
                   #t
                   100
                   (list artifact)))

(define (controller [installer 'zip])
  (make-managed-updater config "https://example.invalid/feed" "artifact.zip" #:installer installer))
(define (phase u)
  (hash-ref (managed-updater-state u) 'phase))

(define (fetch-fixture url
                       key
                       #:key-id kid
                       #:cancel-evt cancel
                       #:trusted-ca-file ca
                       #:maximum-bytes maximum
                       #:connect-timeout-seconds connect
                       #:stall-timeout-seconds stall
                       #:total-timeout-seconds total)
  (check-equal? kid "release")
  manifest)

(test-case "check, selected installer, download and immutable state"
  (define u (controller))
  (define entered (make-semaphore 0))
  (define proceed (make-semaphore 0))
  (parameterize ([current-fetch fetch-fixture]
                 [current-download (lambda (cfg
                                            candidate
                                            path
                                            #:trusted-ca-file ca
                                            #:cancel-evt cancel
                                            #:progress progress
                                            #:connect-timeout-seconds connect
                                            #:stall-timeout-seconds stall
                                            #:total-timeout-seconds total)
                                     (check-equal? (update-candidate-artifact candidate) artifact)
                                     (progress 50)
                                     (semaphore-post entered)
                                     (sync proceed)
                                     (progress 100)
                                     path)])
    (check-equal? (phase u) "idle")
    (check-exn exn:fail? (lambda () (managed-updater-start-download! u)))
    (managed-updater-start-check! u)
    (check-true (managed-updater-wait u 5))
    (check-equal? (phase u) "available")
    (check-equal? (hash-ref (managed-updater-state u) 'availableVersion) "2.0.0")
    (managed-updater-start-download! u)
    (check-not-false (sync/timeout 5 entered))
    (define snapshot (managed-updater-state u))
    (check-true (immutable? snapshot))
    (check-equal? (hash-ref snapshot 'percent) 50)
    (check-false (managed-updater-wait u 0))
    (check-exn exn:fail? (lambda () (managed-updater-start-check! u)))
    (check-exn exn:fail? (lambda () (managed-updater-start-download! u)))
    ;; A late cancellation request is accepted while busy, but successful
    ;; publication by the transport wins over the request.
    (check-true (managed-updater-cancel! u))
    (semaphore-post proceed)
    (check-true (managed-updater-wait u 5))
    (check-equal? (phase u) "downloaded")
    (check-equal? (hash-ref (managed-updater-state u) 'percent) 100)
    (check-equal? (hash-ref snapshot 'percent) 50)
    (check-false (managed-updater-cancel! u))))

(test-case "cancelled check cannot retain an authenticated candidate"
  (define u (controller))
  (define entered (make-semaphore 0))
  (parameterize ([current-fetch (lambda (url
                                         key
                                         #:key-id kid
                                         #:cancel-evt cancel
                                         #:trusted-ca-file ca
                                         #:maximum-bytes maximum
                                         #:connect-timeout-seconds connect
                                         #:stall-timeout-seconds stall
                                         #:total-timeout-seconds total)
                                  (semaphore-post entered)
                                  (sync cancel)
                                  manifest)])
    (managed-updater-start-check! u)
    (check-not-false (sync/timeout 5 entered))
    (check-true (managed-updater-cancel! u))
    (check-true (managed-updater-wait u 5))
    (check-equal? (phase u) "cancelled")
    (check-exn exn:fail? (lambda () (managed-updater-start-download! u))))
  (parameterize ([current-fetch fetch-fixture])
    (managed-updater-start-check! u)
    (check-true (managed-updater-wait u 5))
    (check-equal? (phase u) "available")))

(test-case "wrong installer and failed check never publish a candidate"
  (define u (controller 'msi))
  (parameterize ([current-fetch fetch-fixture])
    (managed-updater-start-check! u)
    (check-true (managed-updater-wait u 5))
    (check-equal? (phase u) "up-to-date"))
  (check-exn exn:fail? (lambda () (managed-updater-start-download! u)))
  (parameterize ([current-fetch (lambda (url
                                         key
                                         #:key-id kid
                                         #:cancel-evt cancel
                                         #:trusted-ca-file ca
                                         #:maximum-bytes maximum
                                         #:connect-timeout-seconds connect
                                         #:stall-timeout-seconds stall
                                         #:total-timeout-seconds total)
                                  (error 'test "private URL or key diagnostics"))])
    (managed-updater-start-check! u)
    (check-true (managed-updater-wait u 5))
    (check-equal? (phase u) "error")
    (check-equal? (hash-ref (managed-updater-state u) 'error) "update-failed"))
  (check-exn exn:fail? (lambda () (managed-updater-start-download! u))))

(test-case "dead worker is reaped rather than leaving controller busy"
  (define u (controller))
  (define owner (make-custodian))
  (define entered (make-semaphore 0))
  (parameterize ([current-custodian owner]
                 [current-fetch (lambda (url
                                         key
                                         #:key-id kid
                                         #:cancel-evt cancel
                                         #:trusted-ca-file ca
                                         #:maximum-bytes maximum
                                         #:connect-timeout-seconds connect
                                         #:stall-timeout-seconds stall
                                         #:total-timeout-seconds total)
                                  (semaphore-post entered)
                                  (sync never-evt))])
    (managed-updater-start-check! u))
  (check-not-false (sync/timeout 5 entered))
  (custodian-shutdown-all owner)
  (check-true (managed-updater-wait u 5))
  (check-equal? (phase u) "error")
  (check-equal? (hash-ref (managed-updater-state u) 'error) "worker-terminated")
  (parameterize ([current-fetch fetch-fixture])
    (managed-updater-start-check! u)
    (check-true (managed-updater-wait u 5))
    (check-equal? (phase u) "available")))

(test-case "download cancellation uses the real transfer event and allows retry"
  (define u (controller))
  (define entered (make-semaphore 0))
  (parameterize ([current-fetch fetch-fixture]
                 [current-download
                  (lambda (cfg
                           candidate
                           path
                           #:trusted-ca-file ca
                           #:cancel-evt cancel
                           #:progress progress
                           #:connect-timeout-seconds connect
                           #:stall-timeout-seconds stall
                           #:total-timeout-seconds total)
                    (progress 25)
                    (semaphore-post entered)
                    (sync cancel)
                    ;; Waybill sees an already-ready cancellation event before connecting
                    ;; to the invalid test URL. No network or filesystem writes needed.
                    (download-update cfg
                                     candidate
                                     path
                                     #:trusted-ca-file ca
                                     #:cancel-evt cancel
                                     #:progress progress))])
    (managed-updater-start-check! u)
    (check-true (managed-updater-wait u 5))
    (check-equal? (phase u) "available")
    (managed-updater-start-download! u)
    (check-not-false (sync/timeout 5 entered))
    (check-true (managed-updater-cancel! u))
    (check-true (managed-updater-wait u 5))
    (check-equal? (phase u) "cancelled")
    (check-false (hash-ref (managed-updater-state u) 'downloadedPath))
    (check-false (hash-ref (managed-updater-state u) 'error)))
  (parameterize ([current-download (lambda (cfg
                                            candidate
                                            path
                                            #:trusted-ca-file ca
                                            #:cancel-evt cancel
                                            #:progress progress
                                            #:connect-timeout-seconds connect
                                            #:stall-timeout-seconds stall
                                            #:total-timeout-seconds total)
                                     (check-false (sync/timeout 0 cancel))
                                     (error 'fixture "download failed"))])
    (managed-updater-start-download! u)
    (check-true (managed-updater-wait u 5))
    (check-equal? (phase u) "error")
    (check-equal? (hash-ref (managed-updater-state u) 'error) "update-failed"))
  (parameterize ([current-download (lambda (cfg
                                            candidate
                                            path
                                            #:trusted-ca-file ca
                                            #:cancel-evt cancel
                                            #:progress progress
                                            #:connect-timeout-seconds connect
                                            #:stall-timeout-seconds stall
                                            #:total-timeout-seconds total)
                                     (check-false (sync/timeout 0 cancel))
                                     (progress 100)
                                     path)])
    (managed-updater-start-download! u)
    (check-true (managed-updater-wait u 5))
    (check-equal? (phase u) "downloaded")
    (check-equal? (hash-ref (managed-updater-state u) 'percent) 100)))

(test-case "controller forwards independent transfer limits"
  (define u
    (make-managed-updater config
                          "https://example.invalid/feed"
                          "artifact.zip"
                          #:maximum-manifest-bytes 4096
                          #:connect-timeout-seconds 2
                          #:check-stall-timeout-seconds 3
                          #:check-total-timeout-seconds 4
                          #:download-stall-timeout-seconds 5
                          #:download-total-timeout-seconds 6))
  (parameterize ([current-fetch (lambda (url
                                         key
                                         #:key-id kid
                                         #:cancel-evt cancel
                                         #:trusted-ca-file ca
                                         #:maximum-bytes maximum
                                         #:connect-timeout-seconds connect
                                         #:stall-timeout-seconds stall
                                         #:total-timeout-seconds total)
                                  (check-equal? (list maximum connect stall total) '(4096 2 3 4))
                                  manifest)]
                 [current-download (lambda (cfg
                                            candidate
                                            path
                                            #:trusted-ca-file ca
                                            #:cancel-evt cancel
                                            #:progress progress
                                            #:connect-timeout-seconds connect
                                            #:stall-timeout-seconds stall
                                            #:total-timeout-seconds total)
                                     (check-equal? (list connect stall total) '(2 5 6))
                                     path)])
    (managed-updater-start-check! u)
    (check-true (managed-updater-wait u 5))
    (check-equal? (phase u) "available")
    (managed-updater-start-download! u)
    (check-true (managed-updater-wait u 5))
    (check-equal? (phase u) "downloaded"))
  (for ([invalid (in-list (list 0 -1 +inf.0 +nan.0))])
    (check-exn exn:fail:contract?
               (lambda ()
                 (make-managed-updater config
                                       "https://example.invalid/feed"
                                       "artifact.zip"
                                       #:check-total-timeout-seconds invalid)))))
