#lang racket/base

;; State for one backend's STA initialization reference. The caller
;; serializes access on the owning Racket place, and supplies native thread
;; IDs (not Racket coroutine identities). Shutdown is intentionally not
;; exposed until outstanding asynchronous COM operations can be drained.

(provide make-com-apartment
         com-apartment-owner
         com-apartment-ensure!)

(struct com-apartment ([owner #:mutable]))

(define (make-com-apartment)
  (com-apartment #f))

(define (com-apartment-ensure! apartment current-native-thread initialize!)
  (define current (current-native-thread))
  (unless (exact-positive-integer? current)
    (error 'com-apartment-ensure! "invalid native thread ID: ~e" current))
  (define owner (com-apartment-owner apartment))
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
     (set-com-apartment-owner! apartment current)])
  (void))
