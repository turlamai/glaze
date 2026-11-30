#lang racket/base

;; Opt-in native acceptance, not a headless unit test.
;; Exit 77 means the host cannot provide the required evidence.
(require racket/port
         racket/string
         racket/system
         glaze/power)

(define platform (system-type 'os))
(define marker (format "GlazePowerReadback-~a" (current-inexact-milliseconds)))
(define marker-a (string-append marker "-A"))
(define marker-b (string-append marker "-B"))

(define-values (command args)
  (case platform
    [(macosx) (values "pmset" '("-g" "assertions"))]
    [(windows) (values "powercfg.exe" '("/requests"))]
    [(unix) (values "systemd-inhibit" '("--list" "--no-pager"))]
    [else (values #f '())]))

(define executable (and command (find-executable-path command)))

(define (unsupported reason)
  (printf "[power-readback] UNAVAILABLE: ~a\n" reason)
  (exit 77))

(unless executable
  (unsupported "native readback command not found"))

(define (readback)
  (define output (open-output-string))
  (define ok?
    (parameterize ([current-output-port output]
                   [current-error-port output])
      (apply system* executable args)))
  (and ok? (get-output-string output)))

(define (contains? output marker)
  (and output (string-contains? output marker)))

(define (await-markers a? b?)
  (let loop ([attempt 0])
    (define output (readback))
    (cond
      [(and output
            (eq? (and (contains? output marker-a) #t) a?)
            (eq? (and (contains? output marker-b) #t) b?))
       #t]
      [(>= attempt 10)
       (when output (displayln output))
       #f]
      [else
       (sleep 0.25)
       (loop (add1 attempt))])))

(unless (readback)
  (unsupported "native readback denied or unavailable"))

(define a #f)
(define b #f)
(define (verify label result)
  (unless result
    (error 'power-readback "FAIL: ~a" label))
  (printf "[power-readback] PASS: ~a\n" label))

(dynamic-wind
  void
  (lambda ()
    (verify "baseline contains neither assertion" (await-markers #f #f))
    (set! a (keep-awake-acquire! marker-a))
    (unless a
      (unsupported "native assertion acquisition denied or unavailable"))
    (verify "first assertion visible" (await-markers #t #f))
    (set! b (keep-awake-acquire! marker-b))
    (verify "second assertion acquired" (keep-awake-token? b))
    (verify "both assertions visible" (await-markers #t #t))
    (verify "first assertion released" (keep-awake-release! a))
    (verify "second assertion remains visible" (await-markers #f #t))
    (verify "second assertion released" (keep-awake-release! b))
    (verify "neither assertion remains" (await-markers #f #f)))
  (lambda ()
    (when a (keep-awake-release! a))
    (when b (keep-awake-release! b))))

(displayln "[power-readback] ALL PASS")
