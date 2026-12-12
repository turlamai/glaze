#lang racket/base

;; Experimental application-owned controller. Transport, authentication and
;; selection are deliberately shared with glaze/update, not reimplemented here.
(require racket/path
         (only-in waybill exn:fail:waybill:transfer? exn:fail:waybill:transfer-reason)
         "update.rkt")

(provide managed-updater?
         make-managed-updater
         managed-updater-state
         managed-updater-start-check!
         managed-updater-start-download!
         managed-updater-cancel!
         managed-updater-wait)

(struct operation (cancel done worker) #:mutable)
(struct managed-updater
        (config url installer component destination ca limits lock snapshot candidate active)
  #:mutable)

(struct transfer-limits
        (manifest-bytes connect check-stall check-total download-stall download-total))

(define (make-managed-updater config
                              url
                              destination
                              #:installer [installer #f]
                              #:component [component 'app]
                              #:trusted-ca-file [ca #f]
                              #:maximum-manifest-bytes [manifest-bytes (* 1024 1024)]
                              #:connect-timeout-seconds [connect 10]
                              #:check-stall-timeout-seconds [check-stall 10]
                              #:check-total-timeout-seconds [check-total 30]
                              #:download-stall-timeout-seconds [download-stall 60]
                              #:download-total-timeout-seconds [download-total 1800])
  (unless (updater-config? config)
    (raise-argument-error 'make-managed-updater "updater-config?" config))
  (unless (and (string? url) (regexp-match? #rx"^https://" url))
    (raise-argument-error 'make-managed-updater "HTTPS URL string" url))
  (unless (path-string? destination)
    (raise-argument-error 'make-managed-updater "path-string?" destination))
  (unless (or (not installer) (symbol? installer))
    (raise-argument-error 'make-managed-updater "(or/c #f symbol?)" installer))
  (unless (memq component '(app cli tool))
    (raise-argument-error 'make-managed-updater "(or/c 'app 'cli 'tool)" component))
  (unless (or (not ca) (path-string? ca))
    (raise-argument-error 'make-managed-updater "(or/c #f path-string?)" ca))
  (unless (exact-positive-integer? manifest-bytes)
    (raise-argument-error 'make-managed-updater "exact-positive-integer?" manifest-bytes))
  (for ([seconds (in-list (list connect check-stall check-total download-stall download-total))])
    (unless (and (real? seconds) (< 0 seconds +inf.0))
      (raise-argument-error 'make-managed-updater "finite positive real?" seconds)))
  (managed-updater
   config
   (string->immutable-string url)
   installer
   component
   (path->complete-path destination)
   (and ca (path->complete-path ca))
   (transfer-limits manifest-bytes connect check-stall check-total download-stall download-total)
   (make-semaphore 1)
   (hasheq 'phase "idle" 'percent 0 'availableVersion #f 'downloadedPath #f 'error #f)
   #f
   #f))

(define (locked u thunk)
  (call-with-semaphore (managed-updater-lock u) thunk))

(define (publish! u . fields)
  (set-managed-updater-snapshot! u (apply hash-set* (managed-updater-snapshot u) fields)))

;; A killed worker cannot leave a permanent busy state. This does not claim
;; that an externally interrupted filesystem operation was rolled back.
(define (reap! u)
  (define op (managed-updater-active u))
  (when (and op (operation-worker op) (thread-dead? (operation-worker op)))
    (publish! u 'phase "error" 'error "worker-terminated" 'downloadedPath #f)
    (set-managed-updater-active! u #f)
    (semaphore-post (operation-done op))))

(define (managed-updater-state u)
  (locked u
          (lambda ()
            (reap! u)
            (managed-updater-snapshot u))))

(define (finish! u op fields #:check? [check? #f] #:candidate [candidate #f])
  (locked u
          (lambda ()
            (when (eq? op (managed-updater-active u))
              ;; Check cancellation and publish the candidate atomically. Download
              ;; success is different: the verified destination already exists.
              (cond
                [(and check? (sync/timeout 0 (semaphore-peek-evt (operation-cancel op))))
                 (publish! u 'phase "cancelled" 'error #f)]
                [else
                 (when check?
                   (set-managed-updater-candidate! u candidate))
                 (apply publish! u fields)])
              (set-managed-updater-active! u #f)
              (semaphore-post (operation-done op))))))

(define (failure-fields e)
  (cond
    [(and (exn:fail:waybill:transfer? e) (eq? (exn:fail:waybill:transfer-reason e) 'cancelled))
     (list 'phase "cancelled" 'error #f)]
    [(exn:fail:waybill:transfer? e)
     (list 'phase
           "error"
           'error
           (string->immutable-string (symbol->string (exn:fail:waybill:transfer-reason e))))]
    [else (list 'phase "error" 'error "update-failed")]))

;; Admission, worker publication and snapshot transitions share one lock.
;; Operations never hold it during transport or signature verification.
(define (start! u phase prepare run)
  (locked u
          (lambda ()
            (reap! u)
            (when (managed-updater-active u)
              (error 'managed-updater "update operation already running"))
            (define input (prepare))
            (define op (operation (make-semaphore 0) (make-semaphore 0) #f))
            (parameterize-break
             #f
             ;; Create the worker before publishing admission. If thread creation
             ;; raises (for example under a shut-down custodian), the old state
             ;; remains intact and there is no worker-less active operation.
             (set-operation-worker!
              op
              (thread (lambda ()
                        (with-handlers ([(lambda (_) #t) (lambda (e)
                                                           (finish! u op (failure-fields e)))])
                          ;; Admission holds the lock until the worker and state are
                          ;; published together. No transfer may begin before that point.
                          (locked u void)
                          (run op input)))))
             (when (equal? phase "checking")
               (set-managed-updater-candidate! u #f)
               (publish! u 'availableVersion #f))
             (publish! u 'phase phase 'percent 0 'error #f 'downloadedPath #f)
             (set-managed-updater-active! u op))
            (void))))

;; Private seams for deterministic headless tests. No caller-supplied fetch
;; or verification hook is exposed in the production API.
(define current-fetch (make-parameter fetch-update-manifest))
(define current-download (make-parameter download-update))

(define (managed-updater-start-check! u)
  (start! u
          "checking"
          (lambda () #f)
          (lambda (op _)
            (define config (managed-updater-config u))
            (define limits (managed-updater-limits u))
            (define manifest
              ((current-fetch) (managed-updater-url u)
                               (updater-config-public-key config)
                               #:key-id (updater-config-expected-key-id config)
                               #:maximum-bytes (transfer-limits-manifest-bytes limits)
                               #:connect-timeout-seconds (transfer-limits-connect limits)
                               #:stall-timeout-seconds (transfer-limits-check-stall limits)
                               #:total-timeout-seconds (transfer-limits-check-total limits)
                               #:cancel-evt (semaphore-peek-evt (operation-cancel op))
                               #:trusted-ca-file (managed-updater-ca u)))
            (define candidate
              (select-update config
                             manifest
                             #:installer (managed-updater-installer u)
                             #:component (managed-updater-component u)))
            (finish! u
                     op
                     (list 'phase
                           (if candidate "available" "up-to-date")
                           'availableVersion
                           (and candidate
                                (string->immutable-string (update-manifest-version manifest))))
                     #:check? #t
                     #:candidate candidate))))

(define (managed-updater-start-download! u)
  (start! u
          "downloading"
          (lambda ()
            (or (managed-updater-candidate u)
                (error 'managed-updater-start-download! "no authenticated update candidate")))
          (lambda (op candidate)
            (define size (update-artifact-size (update-candidate-artifact candidate)))
            (define limits (managed-updater-limits u))
            (define path
              ((current-download)
               (managed-updater-config u)
               candidate
               (managed-updater-destination u)
               #:trusted-ca-file (managed-updater-ca u)
               #:connect-timeout-seconds (transfer-limits-connect limits)
               #:stall-timeout-seconds (transfer-limits-download-stall limits)
               #:total-timeout-seconds (transfer-limits-download-total limits)
               #:cancel-evt (semaphore-peek-evt (operation-cancel op))
               #:progress (lambda (n)
                            (locked u
                                    (lambda ()
                                      (when (eq? op (managed-updater-active u))
                                        (publish! u
                                                  'percent
                                                  (if (zero? size)
                                                      0
                                                      (min 99 (quotient (* n 100) size))))))))))
            ;; Once Waybill returns, publication succeeded. A late cancellation
            ;; request must not change that outcome to cancelled.
            (finish! u
                     op
                     (list 'phase
                           "downloaded"
                           'percent
                           100
                           'downloadedPath
                           (string->immutable-string (path->string path)))))))

(define (managed-updater-cancel! u)
  (locked u
          (lambda ()
            (reap! u)
            (define op (managed-updater-active u))
            (and op
                 (begin
                   (semaphore-post (operation-cancel op))
                   #t)))))

(define (managed-updater-wait u [timeout #f])
  (define op
    (locked u
            (lambda ()
              (reap! u)
              (managed-updater-active u))))
  (cond
    [(not op) #t]
    [else
     (define done
       (choice-evt (semaphore-peek-evt (operation-done op)) (thread-dead-evt (operation-worker op))))
     (and (sync/timeout timeout done)
          (begin
            (managed-updater-state u)
            #t))]))

(module+ test-support
  (provide current-fetch
           current-download))
