#lang racket/base

(require racket/file
         rackunit
         glaze/signing
         glaze/update
         glaze/update-transaction
         (only-in waybill/install/update exn:fail:update? exn:fail:update-phase))

(define work (make-temporary-file "glaze-verified-file-update-~a" 'directory))

(dynamic-wind
 void
 (lambda ()
   (define source (build-path work "new.bin"))
   (define target (build-path work "installed.bin"))
   (define private-key (build-path work "private.pem"))
   (define public-key (build-path work "public.pem"))
   (define (write! path data)
     (call-with-output-file path
                            (lambda (out) (write-bytes data out))
                            #:exists 'truncate/replace
                            #:mode 'binary))
   (write! source #"new")
   (write! target #"old")
   (define config
     (updater-config "dev.glaze.test" "1.0.0" 'stable 'linux 'x64 public-key "release" 0 1024))
   (define artifact
     (update-artifact 'linux
                      'x64
                      "https://example.invalid/new.bin"
                      (sha256-file source)
                      3
                      'portable
                      '()
                      #f
                      'app))
   (define manifest
     (update-manifest "dev.glaze.test"
                      "2.0.0"
                      2
                      'stable
                      "2026-12-10T00:00:00Z"
                      "1.0.0"
                      "1.0.0"
                      #t
                      100
                      (list artifact)))
   (define callbacks '())
   (define (stop _)
     (set! callbacks (cons 'stop callbacks))
     #t)
   (define (health _)
     (set! callbacks (cons 'health callbacks))
     #t)
   (define (restart _)
     (set! callbacks (cons 'restart callbacks))
     #t)
   (define (apply! envelope #:health [check health] #:restart [start restart])
     (apply-verified-file-update! config
                                  envelope
                                  source
                                  target
                                  #:installer 'portable
                                  #:stop stop
                                  #:health-check check
                                  #:restart start))
   (check-exn exn:fail? (lambda () (apply! #"not a signed manifest")))
   (check-equal? callbacks '())
   (check-equal? (file->bytes target) #"old")
   (when (openssl-available?)
     (signing-keygen #:private-key private-key #:public-key public-key)
     (define (signed m [kid "release"])
       (define out (open-output-bytes))
       (write-signed-update-manifest m private-key kid out)
       (get-output-bytes out))
     (define envelope (signed manifest))
     (check-exn #rx"unexpected key" (lambda () (apply! (signed manifest "other"))))
     (check-exn #rx"does not authorize rollback"
                (lambda ()
                  (apply! (signed (struct-copy update-manifest manifest [rollback-allowed? #f])))))
     (write! source #"bad")
     (check-exn #rx"SHA-256" (lambda () (apply! envelope)))
     (check-equal? callbacks '())
     (check-equal? (file->bytes target) #"old")
     (write! source #"new")
     ;; Failed health is precommit and must restore the previous file.
     (check-exn (lambda (e) (and (exn:fail:update? e) (eq? (exn:fail:update-phase e) 'install)))
                (lambda () (apply! envelope #:health (lambda (_) #f))))
     (check-equal? (file->bytes target) #"old")
     (check-equal? callbacks '(stop))
     (set! callbacks '())
     ;; Restart is after commit: a failure is not permission to roll back.
     (check-exn (lambda (e) (and (exn:fail:update? e) (eq? (exn:fail:update-phase e) 'restart)))
                (lambda () (apply! envelope #:restart (lambda (_) #f))))
     (check-equal? (file->bytes target) #"new")
     (check-equal? callbacks '(health stop))
     (write! target #"old")
     (set! callbacks '())
     (check-equal? (apply! envelope) target)
     (check-equal? (file->bytes target) #"new")
     (check-equal? callbacks '(restart health stop))))
 (lambda () (delete-directory/files work)))
