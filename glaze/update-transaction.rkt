#lang racket/base

;; Experimental adapter for caller-owned, unmanaged single-file updates.
;; Native package managers and archive extraction are intentionally excluded.
(require (only-in waybill/install/update apply-file-update!)
         "update.rkt")

(provide apply-verified-file-update!)

(define (apply-verified-file-update! config
                                     signed-envelope
                                     source
                                     destination
                                     #:installer installer
                                     #:component [component 'app]
                                     #:stop stop
                                     #:health-check health-check
                                     #:restart restart
                                     #:maximum-manifest-bytes [maximum (* 1024 1024)])
  (unless (updater-config? config)
    (raise-argument-error 'apply-verified-file-update! "updater-config?" config))
  (unless (memq installer '(appimage portable))
    (raise-argument-error 'apply-verified-file-update! "(or/c 'appimage 'portable)" installer))
  (unless (exact-positive-integer? maximum)
    (raise-argument-error 'apply-verified-file-update! "exact-positive-integer?" maximum))
  (unless (and (bytes? signed-envelope) (<= (bytes-length signed-envelope) maximum))
    (raise-argument-error 'apply-verified-file-update!
                          "signed envelope bytes within configured limit"
                          signed-envelope))
  (for ([callback (in-list (list stop health-check restart))])
    (unless (and (procedure? callback) (procedure-arity-includes? callback 1))
      (raise-argument-error 'apply-verified-file-update!
                            "procedure accepting one path argument"
                            callback)))
  (define key (updater-config-public-key config))
  (define manifest
    (verify-signed-update-manifest (open-input-bytes signed-envelope)
                                   key
                                   #:key-id (updater-config-expected-key-id config)))
  (define candidate (select-update config manifest #:installer installer #:component component))
  (unless candidate
    (error 'apply-verified-file-update! "no eligible authenticated update"))
  ;; Waybill always restores the previous version on a failed precommit
  ;; health check. Do not silently override a feed that forbids rollback.
  (unless (update-manifest-rollback-allowed? manifest)
    (error 'apply-verified-file-update! "manifest does not authorize rollback"))
  (when (> (update-artifact-size (update-candidate-artifact candidate))
           (updater-config-maximum-download-bytes config))
    (error 'apply-verified-file-update! "artifact exceeds configured size limit"))
  (define (verify! path)
    (verify-update-artifact! candidate path #:public-key key)
    #t)
  ;; Reject corrupt input before stopping the application. Verify again on
  ;; Waybill's staged copy, and on the installed file before health approval.
  (verify! source)
  (apply-file-update! source
                      destination
                      #:stop stop
                      #:check verify!
                      #:health-check (lambda (installed)
                                       (verify! installed)
                                       (and (eq? #t (health-check installed)) (verify! installed)))
                      #:restart restart))
