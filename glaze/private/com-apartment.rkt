#lang racket/base

;; State for one backend's STA initialization reference. The caller
;; serializes access on the owning Racket place, and supplies native thread
;; IDs (not Racket coroutine identities). The activity/shutdown gate is pure policy; native integration must
;; account for every outstanding window and callback, serialize transitions,
;; and establish a safe non-callback boundary before requesting shutdown.

(provide make-com-apartment
         com-apartment-owner
         com-apartment-ensure!
         com-apartment-hold!
         com-apartment-release!
         com-apartment-activity-count
         com-apartment-try-shutdown!)

(struct com-apartment ([owner #:mutable] activities [phase #:mutable]))

(define (make-com-apartment)
  (com-apartment #f (make-hasheq) 'idle))

(define (com-apartment-ensure! apartment current-native-thread initialize!)
  (define current (current-native-thread))
  (unless (exact-positive-integer? current)
    (error 'com-apartment-ensure! "invalid native thread ID: ~e" current))
  (define owner (com-apartment-owner apartment))
  (unless (memq (com-apartment-phase apartment) '(idle active))
    (error 'com-apartment-ensure!
           "COM apartment is not available: ~a"
           (com-apartment-phase apartment)))
  (cond
    [owner
     (unless (= owner current)
       (error 'com-apartment-ensure!
              "COM apartment belongs to native thread ~a, not ~a"
              owner
              current))]
    [else
     (define hr (initialize!))
     ;; S_OK and S_FALSE both acquire exactly one initialization
     ;; reference. A failed initialization never establishes ownership.
     (unless (and (exact-integer? hr) (or (= hr 0) (= hr 1)))
       (error 'com-apartment-ensure! "CoInitialize failed: ~e" hr))
     (set-com-apartment-owner! apartment current)
     (set-com-apartment-phase! apartment 'active)])
  (void))

;; Unique activity tokens prevent a late callback from accidentally releasing
;; the lease of a subsequent request. The native owner must retain a window
;; token until native teardown ends, and callback tokens until final Release,
;; not merely until Invoke or the public startup deadline.
(define (com-apartment-hold! apartment kind)
  (unless (eq? (com-apartment-phase apartment) 'active)
    (error 'com-apartment-hold! "COM apartment is not active"))
  (define token (gensym kind))
  (hash-set! (com-apartment-activities apartment) token kind)
  token)

(define (com-apartment-release! apartment token)
  (unless (hash-has-key? (com-apartment-activities apartment) token)
    (error 'com-apartment-release! "unknown or released activity token"))
  (hash-remove! (com-apartment-activities apartment) token))

(define (com-apartment-activity-count apartment)
  (hash-count (com-apartment-activities apartment)))

;; Called only by the native owner at a verified non-callback boundary.
;; safe-boundary? is supplied by the native dispatch owner, not inferred
;; from the public closed flag. A busy/unsafe result never calls shutdown.
;; CoUninitialize may dispatch messages: reject reentrant opens/leases
;; while it is running. If the foreign call raises or escapes, poison the
;; state instead of risking a second uninitialization of unknown ownership.
(define (com-apartment-try-shutdown! apartment current-native-thread safe-boundary? uninitialize!)
  (case (com-apartment-phase apartment)
    [(idle) 'idle]
    [(shutting-down poisoned) 'unavailable]
    [else
     (unless (equal? (com-apartment-owner apartment) (current-native-thread))
       (error 'com-apartment-try-shutdown! "shutdown requires the owning native thread"))
     (cond
       [(positive? (com-apartment-activity-count apartment)) 'busy]
       [(not safe-boundary?) 'unsafe]
       [else
        (set-com-apartment-phase! apartment 'shutting-down)
        (define completed? #f)
        (dynamic-wind void
                      (lambda ()
                        (call-with-continuation-barrier uninitialize!)
                        (set! completed? #t))
                      (lambda ()
                        (if completed?
                            (begin
                              (set-com-apartment-owner! apartment #f)
                              (set-com-apartment-phase! apartment 'idle))
                            (set-com-apartment-phase! apartment 'poisoned))))
        'released])]))
