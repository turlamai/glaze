#lang racket/base

(require rackunit
         glaze/private/com-lifetime)

(test-case "owned references retire once and dispose only at a safe boundary"
  (define queue (make-com-retirement-queue))
  (define disposed 0)
  (define ref (make-com-ref queue (lambda () (set! disposed (add1 disposed)))))
  (check-equal? (com-ref-count ref) 1)
  (check-equal? (com-ref-retain! ref) 2)
  (check-equal? (com-ref-release! ref) 1)
  (check-false (com-retirement-pending? queue))
  (check-equal? (com-ref-release! ref) 0)
  (check-equal? disposed 0)
  (check-true (com-retirement-pending? queue))
  (check-exn exn:fail? (lambda () (com-ref-retain! ref)))
  (check-exn exn:fail? (lambda () (com-ref-release! ref)))
  (com-retirement-drain! queue)
  (com-retirement-drain! queue)
  (check-equal? disposed 1)
  (check-false (com-retirement-pending? queue)))

(test-case "invocation holds a temporary reference across reentrant release"
  (define queue (make-com-retirement-queue))
  (define disposed? #f)
  (define ref (make-com-ref queue (lambda () (set! disposed? #t))))
  (check-equal? (call-with-com-ref ref
                                   (lambda ()
                                     (check-equal? (com-ref-release! ref) 1)
                                     (check-false (com-retirement-pending? queue))
                                     'result))
                'result)
  (check-equal? (com-ref-count ref) 0)
  (check-false disposed?)
  (com-retirement-drain! queue)
  (check-true disposed?))

(test-case "exception in invocation releases the temporary reference"
  (define queue (make-com-retirement-queue))
  (define ref (make-com-ref queue void))
  (check-exn exn:fail? (lambda () (call-with-com-ref ref (lambda () (error 'test "failure")))))
  (check-equal? (com-ref-count ref) 1)
  (check-false (com-retirement-pending? queue))
  (check-equal? (com-ref-release! ref) 0)
  (com-retirement-drain! queue))

(test-case "a reentrant drain does not dispose the active retirement twice"
  (define queue (make-com-retirement-queue))
  (define disposed 0)
  (define ref
    (make-com-ref queue
                  (lambda ()
                    (set! disposed (add1 disposed))
                    (com-retirement-drain! queue))))
  (check-equal? (com-ref-release! ref) 0)
  (com-retirement-drain! queue)
  (check-equal? disposed 1))

(test-case "failed disposal leaves other retirements queued"
  (define queue (make-com-retirement-queue))
  (define disposed? #f)
  (define good (make-com-ref queue (lambda () (set! disposed? #t))))
  (define bad (make-com-ref queue (lambda () (error 'test "dispose failed"))))
  (check-equal? (com-ref-release! good) 0)
  (check-equal? (com-ref-release! bad) 0)
  (check-exn exn:fail? (lambda () (com-retirement-drain! queue)))
  (check-true (com-retirement-pending? queue))
  (check-false disposed?)
  (com-retirement-drain! queue)
  (check-true disposed?)
  (check-false (com-retirement-pending? queue)))

(test-case "retirement queues isolate independent owners"
  (define a (make-com-retirement-queue))
  (define b (make-com-retirement-queue))
  (define a-disposed? #f)
  (define b-disposed? #f)
  (define a-ref (make-com-ref a (lambda () (set! a-disposed? #t))))
  (define b-ref (make-com-ref b (lambda () (set! b-disposed? #t))))
  (check-equal? (com-ref-release! a-ref) 0)
  (check-equal? (com-ref-release! b-ref) 0)
  (com-retirement-drain! a)
  (check-true a-disposed?)
  (check-false b-disposed?)
  (com-retirement-drain! b)
  (check-true b-disposed?))
