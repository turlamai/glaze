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
