#lang racket/base

(require rackunit
         glaze/private/com-apartment)

(test-case "many windows reuse a single successful native initialization"
  (define apartment (make-com-apartment))
  (define calls 0)
  (define (initialize!)
    (set! calls (add1 calls))
    0)
  (for ([_ (in-range 100)])
    (com-apartment-ensure! apartment (lambda () 42) initialize!))
  (check-equal? calls 1)
  (check-equal? (com-apartment-owner apartment) 42))

(test-case "S_FALSE is a successful owned initialization"
  (define apartment (make-com-apartment))
  (define calls 0)
  (for ([_ (in-range 2)])
    (com-apartment-ensure! apartment
                           (lambda () 42)
                           (lambda ()
                             (set! calls (add1 calls))
                             1)))
  (check-equal? calls 1)
  (check-equal? (com-apartment-owner apartment) 42))

(test-case "failed initialization never establishes the owner"
  (define apartment (make-com-apartment))
  (check-exn exn:fail?
             (lambda () (com-apartment-ensure! apartment (lambda () 42) (lambda () -2147417850))))
  (check-false (com-apartment-owner apartment))
  (com-apartment-ensure! apartment (lambda () 42) (lambda () 0))
  (check-equal? (com-apartment-owner apartment) 42))

(test-case "wrong OS thread is rejected without reinitializing"
  (define apartment (make-com-apartment))
  (com-apartment-ensure! apartment (lambda () 42) (lambda () 0))
  (define called? #f)
  (check-exn exn:fail?
             (lambda ()
               (com-apartment-ensure! apartment
                                      (lambda () 43)
                                      (lambda ()
                                        (set! called? #t)
                                        0))))
  (check-false called?)
  (check-equal? (com-apartment-owner apartment) 42))

(test-case "startup timeout does not release a late callback's apartment activity"
  (define apartment (make-com-apartment))
  (define shutdowns 0)
  (define (shutdown!)
    (set! shutdowns (add1 shutdowns)))
  (com-apartment-ensure! apartment (lambda () 42) (lambda () 0))
  (define window (com-apartment-hold! apartment 'window))
  (define callback (com-apartment-hold! apartment 'completion))
  (com-apartment-release! apartment window)
  (check-equal? (com-apartment-activity-count apartment) 1)
  (check-eq? (com-apartment-try-shutdown! apartment (lambda () 42) #t shutdown!) 'busy)
  (check-equal? shutdowns 0)
  (com-apartment-release! apartment callback)
  (check-eq? (com-apartment-try-shutdown! apartment (lambda () 42) #f shutdown!) 'unsafe)
  (check-eq? (com-apartment-try-shutdown! apartment (lambda () 42) #t shutdown!) 'released)
  (check-equal? shutdowns 1)
  (check-false (com-apartment-owner apartment))
  (check-eq? (com-apartment-try-shutdown! apartment (lambda () 42) #t shutdown!) 'idle)
  (check-equal? shutdowns 1))

(test-case "overlapping windows and callbacks retire independently"
  (define apartment (make-com-apartment))
  (com-apartment-ensure! apartment (lambda () 42) (lambda () 1))
  (define a (com-apartment-hold! apartment 'window))
  (define b (com-apartment-hold! apartment 'window))
  (define c (com-apartment-hold! apartment 'completion))
  (com-apartment-release! apartment a)
  (check-exn exn:fail? (lambda () (com-apartment-release! apartment a)))
  (com-apartment-release! apartment c)
  (check-equal? (com-apartment-activity-count apartment) 1)
  (check-eq? (com-apartment-try-shutdown! apartment (lambda () 42) #t void) 'busy)
  (com-apartment-release! apartment b)
  (check-eq? (com-apartment-try-shutdown! apartment (lambda () 42) #t void) 'released)
  (com-apartment-ensure! apartment (lambda () 42) (lambda () 0))
  (define reopened (com-apartment-hold! apartment 'window))
  (check-exn exn:fail? (lambda () (com-apartment-release! apartment b)))
  (check-equal? (com-apartment-activity-count apartment) 1)
  (com-apartment-release! apartment reopened))

(test-case "shutdown requires owning thread and rejects reentrant native dispatch"
  (define apartment (make-com-apartment))
  (com-apartment-ensure! apartment (lambda () 42) (lambda () 0))
  (check-exn exn:fail?
             (lambda () (com-apartment-try-shutdown! apartment (lambda () 43) #t void)))
  (check-equal? (com-apartment-owner apartment) 42)
  (check-eq?
   (com-apartment-try-shutdown!
    apartment
    (lambda () 42)
    #t
    (lambda ()
      (check-exn exn:fail? (lambda () (com-apartment-hold! apartment 'window)))
      (check-exn exn:fail?
                 (lambda () (com-apartment-ensure! apartment (lambda () 42) (lambda () 0))))
      (check-eq? (com-apartment-try-shutdown! apartment (lambda () 42) #t void) 'unavailable)))
   'released))

(test-case "uncertain native shutdown failure cannot double release"
  (define apartment (make-com-apartment))
  (com-apartment-ensure! apartment (lambda () 42) (lambda () 0))
  (check-exn exn:fail?
             (lambda ()
               (com-apartment-try-shutdown! apartment
                                            (lambda () 42)
                                            #t
                                            (lambda () (error 'test "shutdown failed")))))
  (check-eq? (com-apartment-try-shutdown! apartment (lambda () 42) #t void) 'unavailable)
  (check-exn exn:fail?
             (lambda () (com-apartment-ensure! apartment (lambda () 42) (lambda () 0)))))
