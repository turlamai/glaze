#lang racket/base

(require rackunit
         glaze/private/close-completion)

(test-case "all waiters observe a sticky completion"
  (define done (make-semaphore 0))
  (define release-owner (make-semaphore 0))
  (define owner
    (thread (lambda ()
              (sync release-owner)
              (semaphore-post done))))
  (define results (make-channel))
  (define waiters
    (for/list ([i (in-range 3)])
      (thread (lambda ()
                (channel-put results (wait-for-close-completion done owner))))))
  (check-false (sync/timeout 0 results))
  (semaphore-post release-owner)
  (for ([i (in-range 3)])
    (check-eq? (sync/timeout 5 results) 'completed))
  (for ([waiter (in-list waiters)])
    (check-not-false (sync/timeout 5 (thread-dead-evt waiter))))
  (check-not-false (sync/timeout 5 (thread-dead-evt owner)))
  (check-eq? (wait-for-close-completion done owner) 'completed))

(test-case "owner termination wakes an existing waiter without publishing completion"
  (define done (make-semaphore 0))
  (define owner (thread (lambda () (sync never-evt))))
  (define results (make-channel))
  (define waiter
    (thread (lambda () (channel-put results (wait-for-close-completion done owner)))))
  (check-false (sync/timeout 0 results))
  (kill-thread owner)
  (check-eq? (sync/timeout 5 results) 'owner-terminated)
  (check-not-false (sync/timeout 5 (thread-dead-evt waiter)))
  (check-false (sync/timeout 0 (semaphore-peek-evt done)))
  (check-eq? (wait-for-close-completion done owner) 'owner-terminated))

(test-case "completion takes priority when both events are ready"
  (define done (make-semaphore 0))
  (define owner (thread (lambda () (semaphore-post done))))
  (check-not-false (sync/timeout 5 (thread-dead-evt owner)))
  (for ([i (in-range 100)])
    (check-eq? (wait-for-close-completion done owner) 'completed)))
