#lang racket/base

;; A native teardown attempt has one owner and one sticky completion
;; semaphore. The owner posts only after the teardown attempt returns.
;; If the owner dies first, no waiter may infer successful native cleanup
;; or take over partially released foreign resources.

(provide wait-for-close-completion)

(define (wait-for-close-completion done owner)
  (define completed (semaphore-peek-evt done))
  (define result
    (sync (handle-evt completed (lambda (_) 'completed))
          (handle-evt (thread-dead-evt owner) (lambda (_) 'owner-terminated))))
  ;; Completion and thread death can both be ready. Prefer the sticky
  ;; completion signal regardless of which event sync selected.
  (if (or (eq? result 'completed) (sync/timeout 0 completed))
      'completed
      'owner-terminated))
