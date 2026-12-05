#lang racket/base

;; Pure ownership model for STA-bound COM callback objects. No Windows DLL
;; dependencies, so all desktop CI targets can exercise it. A zero count
;; retires an object; per-object executable trampolines must not be freed
;; on their own callback stack. Drain on the owning apartment at a safe
;; boundary. Shared process-lifetime trampolines may retire only their
;; per-object data after its last use, without freeing executing code.

(provide make-com-retirement-queue
         com-retirement-pending?
         com-retirement-drain!
         make-com-ref
         com-ref-count
         com-ref-retain!
         com-ref-release!
         call-with-com-ref)

(struct retirement-queue ([pending #:mutable] [draining? #:mutable]))
(struct com-ref ([count #:mutable] queue dispose))

(define (make-com-retirement-queue)
  (retirement-queue '() #f))

(define (com-retirement-pending? queue)
  (not (null? (retirement-queue-pending queue))))

(define (make-com-ref queue dispose)
  (unless (retirement-queue? queue)
    (raise-argument-error 'make-com-ref "retirement-queue?" queue))
  (unless (and (procedure? dispose) (procedure-arity-includes? dispose 0))
    (raise-argument-error 'make-com-ref "(procedure-arity-includes/c 0)" dispose))
  (com-ref 1 queue dispose))

(define (com-ref-retain! ref)
  (define count (com-ref-count ref))
  (when (zero? count)
    (error 'com-ref-retain! "cannot resurrect a retired COM object"))
  (define next (add1 count))
  (set-com-ref-count! ref next)
  next)

(define (com-ref-release! ref)
  (define count (com-ref-count ref))
  (when (zero? count)
    (error 'com-ref-release! "COM reference count is already zero"))
  (define next (sub1 count))
  (set-com-ref-count! ref next)
  (when (zero? next)
    (define queue (com-ref-queue ref))
    ;; Capture ref as well as its disposer: the ownership record stays
    ;; reachable until retirement has been drained.
    (set-retirement-queue-pending! queue
                                   (cons (lambda () ((com-ref-dispose ref)))
                                         (retirement-queue-pending queue))))
  next)

(define (call-with-com-ref ref proc)
  (dynamic-wind (lambda () (com-ref-retain! ref)) proc (lambda () (com-ref-release! ref))))

(define (com-retirement-drain! queue)
  (unless (retirement-queue-draining? queue)
    (dynamic-wind (lambda () (set-retirement-queue-draining?! queue #t))
                  (lambda ()
                    (let loop ()
                      (define pending (retirement-queue-pending queue))
                      (unless (null? pending)
                        ;; Remove before invoking: a raising disposer is never called
                        ;; twice, and unprocessed retirements remain queued.
                        (set-retirement-queue-pending! queue (cdr pending))
                        ((car pending))
                        (loop))))
                  (lambda () (set-retirement-queue-draining?! queue #f))))
  (void))
