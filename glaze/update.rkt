#lang racket/base

;; Glaze supports both the original lightweight update check and a signed,
;; bounded update pipeline suitable for installed desktop applications.
;; Platform-specific elevation and process replacement stay in adapters;
;; the security-sensitive selection, verification, and rollback live here.

(require json
         net/base64
         net/http-client
         net/url
         racket/file
         racket/list
         racket/path
         racket/port
         racket/string
         "semver.rkt"
         "signing.rkt")

(provide newer-version?
         verify-file-sha256
         semver?
         semver-compare
         semver<?
         semver<=?
         semver=?
         semver>=?
         semver>?
         valid-update-channel?
         channel-accepts-version?
         update-manifest-schema-version
         (struct-out update-artifact)
         (struct-out update-manifest)
         (struct-out updater-config)
         (struct-out update-candidate)
         (struct-out install-plan)
         update-manifest->payload-bytes
         payload-bytes->update-manifest
         write-signed-update-manifest
         read-signed-update-manifest
         verify-signed-update-manifest
         fetch-update-manifest
         select-update
         download-update
         verify-update-artifact!
         make-install-plan
         make-replace-install-plan
         execute-install-plan!
         make-managed-updater
         managed-updater?
         managed-updater-state
         managed-updater-check!
         managed-updater-download!
         managed-updater-start-download!
         managed-updater-wait
         managed-updater-cancel!)

(define update-manifest-schema-version 1)

(struct update-artifact (platform architecture url sha256 size installer arguments signature)
  #:transparent)
(struct update-manifest
        (application-id version
                        build
                        channel
                        published-at
                        minimum-version
                        previous-version
                        rollback-allowed?
                        rollout
                        artifacts)
  #:transparent)
(struct updater-config
        (application-id current-version
                        channel
                        platform
                        architecture
                        public-key
                        expected-key-id
                        rollout-bucket
                        maximum-download-bytes)
  #:transparent)
(struct update-candidate (manifest artifact) #:transparent)
(struct install-plan (candidate downloaded-path backup-path install restart rollback) #:transparent)

;; --------------------------------------------------------------------------
;; Shared transport: user agent, redirect policy, bounded input. The signed
;; manifest fetch and the artifact download both ride on this; there is no
;; unsigned manifest path — a feed that glaze will act on is always
;; Ed25519-verified first.

(define updater-user-agent '("User-Agent: Glaze-Updater/1"))
(define updater-max-redirects 10)
(define redirect-statuses '(301 302 303 307 308))

(define (status-code status who)
  (define text (bytes->string/latin-1 status))
  (define match (regexp-match #px"(?:^|[ ])([0-9]{3})(?:[ ]|$)" text))
  (unless match
    (error who "invalid HTTP status line: ~a" text))
  (string->number (second match)))

(define (response-header headers wanted)
  (for/or ([line (in-list headers)])
    (define text (bytes->string/latin-1 line))
    (define separator
      (for/or ([character (in-string text)]
               [index (in-naturals)]
               #:when (char=? character #\:))
        index))
    (and separator
         (string-ci=? (substring text 0 separator) wanted)
         (string-trim (substring text (add1 separator))))))

(define (http-url? value)
  (and (string? value)
       (with-handlers ([exn:fail? (lambda (_) #f)])
         (define parsed (string->url value))
         (and (member (string-downcase (or (url-scheme parsed) "")) '("http" "https"))
              (non-empty-string? (url-host parsed))))))

;; Return the response body after resolving redirects ourselves.  In
;; particular, http-sendrecv/url does not follow the GitHub release aliases
;; used by desktop updaters.  The caller owns the returned input port.
(define (open-update-input url who #:https-only? [https-only? #f])
  (let loop ([current-url url]
             [remaining updater-max-redirects])
    (unless (http-url? current-url)
      (raise-arguments-error who "URL is not absolute HTTP(S)" "url" current-url))
    (when (and https-only? (not (https-url? current-url)))
      (raise-arguments-error who "redirect target must use HTTPS" "url" current-url))
    (define-values (status headers input)
      (http-sendrecv/url (string->url current-url) #:headers updater-user-agent))
    (define code (status-code status who))
    (define location (and (member code redirect-statuses) (response-header headers "Location")))
    (cond
      [location
       (close-input-port input)
       (when (zero? remaining)
         (error who "too many redirects fetching ~a" url))
       (define next-url (url->string (combine-url/relative (string->url current-url) location)))
       (loop next-url (sub1 remaining))]
      [(<= 200 code 299) input]
      [else
       (close-input-port input)
       (error who "HTTP request failed with status ~a for ~a" code current-url)])))

(define (verify-file-sha256 path expected-hex)
  (and (string? expected-hex)
       (regexp-match? #px"^[0-9A-Fa-f]{64}$" (string-trim expected-hex))
       (file-exists? path)
       (with-handlers ([exn:fail? (lambda (_) #f)])
         (string-ci=? (sha256-file path) (string-trim expected-hex)))))

;; Keep accepting the historical "1.10" form while using exact SemVer 2.0
;; precedence whenever both inputs are complete semantic versions.
(define (newer-version? candidate current)
  (cond
    [(and (semver? candidate) (semver? current)) (semver>? candidate current)]
    [else
     (define (segments value)
       (for/list ([segment (in-list (string-split value "."))]
                  #:when (non-empty-string? segment))
         (or (string->number segment) 0)))
     (define left (segments candidate))
     (define right (segments current))
     (define length* (max (length left) (length right)))
     (let loop ([left (append left (make-list (- length* (length left)) 0))]
                [right (append right (make-list (- length* (length right)) 0))])
       (cond
         [(null? left) #f]
         [(> (first left) (first right)) #t]
         [(< (first left) (first right)) #f]
         [else (loop (rest left) (rest right))]))]))

;; --------------------------------------------------------------------------
;; Signed manifest format

(define (required object key predicate expected)
  (define value
    (hash-ref object
              key
              (lambda ()
                (raise-arguments-error 'payload-bytes->update-manifest
                                       "manifest field is missing"
                                       "field"
                                       key))))
  (unless (predicate value)
    (raise-arguments-error 'payload-bytes->update-manifest
                           "manifest field has invalid type or value"
                           "field"
                           key
                           "expected"
                           expected
                           "value"
                           value))
  value)

(define (artifact->jsexpr artifact)
  (hasheq 'platform
          (symbol->string (update-artifact-platform artifact))
          'architecture
          (symbol->string (update-artifact-architecture artifact))
          'url
          (update-artifact-url artifact)
          'sha256
          (string-downcase (update-artifact-sha256 artifact))
          'size
          (update-artifact-size artifact)
          'installer
          (symbol->string (update-artifact-installer artifact))
          'arguments
          (update-artifact-arguments artifact)
          'signature
          (or (update-artifact-signature artifact) 'null)))

(define (update-manifest->payload-bytes manifest)
  (unless (update-manifest? manifest)
    (raise-argument-error 'update-manifest->payload-bytes "update-manifest?" manifest))
  (define output (open-output-bytes))
  (write-json (hasheq 'schema
                      update-manifest-schema-version
                      'application_id
                      (update-manifest-application-id manifest)
                      'version
                      (update-manifest-version manifest)
                      'build
                      (update-manifest-build manifest)
                      'channel
                      (symbol->string (update-manifest-channel manifest))
                      'published_at
                      (update-manifest-published-at manifest)
                      'minimum_version
                      (update-manifest-minimum-version manifest)
                      'previous_version
                      (or (update-manifest-previous-version manifest) 'null)
                      'rollback_allowed
                      (update-manifest-rollback-allowed? manifest)
                      'rollout
                      (update-manifest-rollout manifest)
                      'artifacts
                      (map artifact->jsexpr (update-manifest-artifacts manifest)))
              output)
  (define payload (get-output-bytes output))
  ;; Refuse to sign a value that the updater itself would reject.
  (void (payload-bytes->update-manifest payload))
  payload)

(define (jsexpr->artifact value)
  (unless (hash? value)
    (raise-argument-error 'payload-bytes->update-manifest "artifact object" value))
  (define sha256
    (required value
              'sha256
              (lambda (candidate)
                (and (string? candidate) (regexp-match? #px"^[0-9A-Fa-f]{64}$" candidate)))
              "64 hexadecimal SHA-256 characters"))
  (define signature (hash-ref value 'signature 'null))
  (unless (or (eq? signature 'null) (string? signature))
    (raise-arguments-error 'payload-bytes->update-manifest
                           "artifact signature must be null or base64 text"
                           "value"
                           signature))
  (update-artifact (string->symbol (required value 'platform string? "string"))
                   (string->symbol (required value 'architecture string? "string"))
                   (required value
                             'url
                             (lambda (candidate)
                               (and (string? candidate) (regexp-match? #px"^https://" candidate)))
                             "HTTPS URL")
                   (string-downcase sha256)
                   (required value 'size exact-nonnegative-integer? "non-negative integer")
                   (string->symbol (required value 'installer string? "string"))
                   (required value
                             'arguments
                             (lambda (candidate) (and (list? candidate) (andmap string? candidate)))
                             "array of strings")
                   (and (not (eq? signature 'null)) signature)))

(define (payload-bytes->update-manifest payload)
  (define value
    (with-handlers ([exn:fail? (lambda (error)
                                 (raise-arguments-error 'payload-bytes->update-manifest
                                                        "payload is not valid JSON"
                                                        "detail"
                                                        (exn-message error)))])
      (read-json (open-input-bytes payload))))
  (unless (hash? value)
    (raise-argument-error 'payload-bytes->update-manifest "JSON object payload" value))
  (define schema (required value 'schema exact-integer? "integer"))
  (unless (= schema update-manifest-schema-version)
    (raise-arguments-error 'payload-bytes->update-manifest
                           "unsupported update manifest schema"
                           "configured"
                           schema
                           "supported"
                           update-manifest-schema-version))
  (define version (required value 'version semver? "SemVer 2.0 string"))
  (define channel (string->symbol (required value 'channel string? "string")))
  (unless (valid-update-channel? channel)
    (raise-arguments-error 'payload-bytes->update-manifest
                           "unsupported release channel"
                           "channel"
                           channel))
  (unless (channel-accepts-version? channel version)
    (raise-arguments-error 'payload-bytes->update-manifest
                           "version is incompatible with its release channel"
                           "version"
                           version
                           "channel"
                           channel))
  (define previous (hash-ref value 'previous_version 'null))
  (unless (or (eq? previous 'null) (semver? previous))
    (raise-arguments-error 'payload-bytes->update-manifest
                           "previous_version must be null or SemVer"
                           "value"
                           previous))
  (update-manifest
   (required value
             'application_id
             (lambda (candidate) (and (string? candidate) (non-empty-string? candidate)))
             "non-empty string")
   version
   (required value 'build exact-positive-integer? "positive integer")
   channel
   (required value
             'published_at
             (lambda (candidate)
               (and (string? candidate)
                    (regexp-match? #px"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"
                                   candidate)))
             "UTC RFC 3339 timestamp")
   (required value 'minimum_version semver? "SemVer 2.0 string")
   (and (not (eq? previous 'null)) previous)
   (required value 'rollback_allowed boolean? "boolean")
   (required value
             'rollout
             (lambda (candidate) (and (exact-integer? candidate) (<= 0 candidate 100)))
             "integer from 0 through 100")
   (map jsexpr->artifact (required value 'artifacts list? "array"))))

(define (bytes->base64-string value)
  (bytes->string/utf-8 (base64-encode value #"")))

(define (base64-string->bytes who value)
  (unless (string? value)
    (raise-argument-error who "string?" value))
  (with-handlers ([exn:fail? (lambda (_)
                               (raise-arguments-error who "invalid base64 value" "value" value))])
    (base64-decode (string->bytes/utf-8 value))))

(define (write-signed-update-manifest manifest
                                      private-key
                                      key-id
                                      #:password [password #f]
                                      [output (current-output-port)])
  (unless (and (string? key-id) (non-empty-string? key-id))
    (raise-argument-error 'write-signed-update-manifest "non-empty string?" key-id))
  (define payload (update-manifest->payload-bytes manifest))
  (define signature (sign-bytes payload #:private-key private-key #:password password))
  (write-json (hasheq 'schema
                      update-manifest-schema-version
                      'payload
                      (bytes->base64-string payload)
                      'signature
                      (hasheq 'algorithm "ed25519" 'key_id key-id 'value signature))
              output)
  (newline output))

(define (read-signed-update-wrapper input)
  (define value (read-json input))
  (unless (hash? value)
    (raise-argument-error 'read-signed-update-manifest "JSON object" value))
  (define schema (required value 'schema exact-integer? "integer"))
  (unless (= schema update-manifest-schema-version)
    (raise-arguments-error 'read-signed-update-manifest
                           "unsupported signed wrapper schema"
                           "configured"
                           schema
                           "supported"
                           update-manifest-schema-version))
  (define signature (required value 'signature hash? "object"))
  (define algorithm (required signature 'algorithm string? "string"))
  (unless (string=? algorithm "ed25519")
    (raise-arguments-error 'read-signed-update-manifest
                           "unsupported manifest signature algorithm"
                           "algorithm"
                           algorithm))
  (define payload
    (base64-string->bytes 'read-signed-update-manifest
                          (required value 'payload string? "base64 string")))
  (values payload
          (required signature 'key_id string? "string")
          (required signature 'value string? "base64 string")))

;; The public reader remains an explicitly unverified inspection API.
(define (read-signed-update-manifest input)
  (define-values (payload key-id signature) (read-signed-update-wrapper input))
  (values (payload-bytes->update-manifest payload) payload key-id signature))

(define (verify-signed-update-manifest input public-key #:key-id [expected-key-id #f])
  (define-values (payload key-id signature) (read-signed-update-wrapper input))
  (when (and expected-key-id (not (string=? expected-key-id key-id)))
    (raise-arguments-error 'verify-signed-update-manifest
                           "manifest was signed by an unexpected key"
                           "expected"
                           expected-key-id
                           "actual"
                           key-id))
  (unless (verify-bytes payload #:public-key public-key #:signature signature)
    (error 'verify-signed-update-manifest "Ed25519 manifest signature verification failed"))
  (payload-bytes->update-manifest payload))

;; --------------------------------------------------------------------------
;; Selection, bounded download, verification, and rollback orchestration

(define (copy-limited! input output limit who #:progress [progress void])
  (define buffer (make-bytes 65536))
  (let loop ([total 0])
    (define count (read-bytes-avail! buffer input))
    (cond
      [(eof-object? count) total]
      [else
       (define next (+ total count))
       (when (> next limit)
         (error who "response exceeds configured byte limit"))
       (write-bytes buffer output 0 count)
       (progress next)
       (loop next)])))

(define (https-url? value)
  (and (http-url? value) (string-ci=? (url-scheme (string->url value)) "https")))

(define (fetch-update-manifest manifest-url
                               public-key
                               #:key-id [key-id #f]
                               #:maximum-bytes [maximum-bytes (* 1024 1024)])
  (unless (https-url? manifest-url)
    (raise-argument-error 'fetch-update-manifest "HTTPS URL string" manifest-url))
  (define input (open-update-input manifest-url 'fetch-update-manifest #:https-only? #t))
  (dynamic-wind void
                (lambda ()
                  (define output (open-output-bytes))
                  (copy-limited! input output maximum-bytes 'fetch-update-manifest)
                  (verify-signed-update-manifest (open-input-bytes (get-output-bytes output))
                                                 public-key
                                                 #:key-id key-id))
                (lambda () (close-input-port input))))

(define (select-update config manifest)
  (unless (updater-config? config)
    (raise-argument-error 'select-update "updater-config?" config))
  (unless (update-manifest? manifest)
    (raise-argument-error 'select-update "update-manifest?" manifest))
  (cond
    [(not (string=? (updater-config-application-id config) (update-manifest-application-id manifest)))
     (error 'select-update "update manifest application identity mismatch")]
    [(not (eq? (updater-config-channel config) (update-manifest-channel manifest))) #f]
    [(not (semver>? (update-manifest-version manifest) (updater-config-current-version config))) #f]
    [(semver<? (updater-config-current-version config) (update-manifest-minimum-version manifest)) #f]
    [(>= (updater-config-rollout-bucket config) (update-manifest-rollout manifest)) #f]
    [else
     (define artifact
       (for/first ([item (in-list (update-manifest-artifacts manifest))]
                   #:when (and (eq? (update-artifact-platform item) (updater-config-platform config))
                               (eq? (update-artifact-architecture item)
                                    (updater-config-architecture config))))
         item))
     (and artifact (update-candidate manifest artifact))]))

(define (verify-update-artifact! candidate path #:public-key [public-key #f])
  (unless (update-candidate? candidate)
    (raise-argument-error 'verify-update-artifact! "update-candidate?" candidate))
  (define artifact (update-candidate-artifact candidate))
  (unless (= (file-size path) (update-artifact-size artifact))
    (raise-arguments-error 'verify-update-artifact!
                           "download size does not match signed manifest"
                           "expected"
                           (update-artifact-size artifact)
                           "actual"
                           (file-size path)))
  (define actual (string-downcase (sha256-file path)))
  (unless (string=? actual (update-artifact-sha256 artifact))
    (raise-arguments-error 'verify-update-artifact!
                           "download SHA-256 does not match signed manifest"
                           "expected"
                           (update-artifact-sha256 artifact)
                           "actual"
                           actual))
  (when (update-artifact-signature artifact)
    (unless public-key
      (error 'verify-update-artifact! "artifact signature is present but no public key was supplied"))
    (unless (verify-signature path
                              #:public-key public-key
                              #:signature (update-artifact-signature artifact)
                              #:expected-sha256 (update-artifact-sha256 artifact))
      (error 'verify-update-artifact! "Ed25519 artifact signature verification failed")))
  path)

;; Progress is cumulative bytes written to the unverified staging file.
;; The destination is published only after all signed checks pass.
(define (download-update config candidate destination #:progress [progress void])
  (unless (and (procedure? progress) (procedure-arity-includes? progress 1))
    (raise-argument-error 'download-update "procedure accepting one argument" progress))
  (define artifact (update-candidate-artifact candidate))
  (define maximum (updater-config-maximum-download-bytes config))
  (unless (https-url? (update-artifact-url artifact))
    (error 'download-update "signed artifact URL must use HTTPS"))
  (when (> (update-artifact-size artifact) maximum)
    (error 'download-update "signed artifact size exceeds configured download limit"))
  (make-parent-directory* destination)
  ;; Unique sibling staging avoids competing downloads deleting one another.
  (define partial (make-temporary-file "glaze-update-~a.partial" #f
                                       (path-only (path->complete-path destination))))
  (dynamic-wind
   void
   (lambda ()
     (define input
       (open-update-input (update-artifact-url artifact) 'download-update #:https-only? #t))
     (dynamic-wind
      void
      (lambda ()
        (call-with-output-file partial
          #:exists 'truncate/replace
          #:mode 'binary
          (lambda (output)
            (copy-limited! input output (min maximum (update-artifact-size artifact))
                           'download-update #:progress progress))))
      (lambda () (close-input-port input)))
     (verify-update-artifact! candidate partial #:public-key (updater-config-public-key config))
     (rename-file-or-directory partial destination #t)
     destination)
   (lambda ()
     (when (file-exists? partial)
       (delete-file partial)))))

;; Managed state is immutable at the snapshot boundary. A single operation
;; owns the instance until its terminal state has been published.
(struct managed-updater (config manifest-url destination after-download lock snapshot candidate worker)
  #:mutable)

(define (make-managed-updater config manifest-url destination
                              #:after-download [after-download (lambda (path candidate) path)])
  (unless (updater-config? config)
    (raise-argument-error 'make-managed-updater "updater-config?" config))
  (unless (https-url? manifest-url)
    (raise-argument-error 'make-managed-updater "HTTPS URL string" manifest-url))
  (unless (and (procedure? destination) (procedure-arity-includes? destination 1))
    (raise-argument-error 'make-managed-updater "procedure accepting one argument" destination))
  (unless (and (procedure? after-download) (procedure-arity-includes? after-download 2))
    (raise-argument-error 'make-managed-updater "procedure accepting two arguments" after-download))
  (managed-updater config manifest-url destination after-download (make-semaphore 1)
                   (hasheq 'phase "idle" 'percent 0 'message #f
                           'availableVersion #f 'downloadedPath #f)
                   #f #f))

(define (managed-updater-state u)
  (call-with-semaphore (managed-updater-lock u)
    (lambda () (managed-updater-snapshot u))))

(define (managed-publish! u . fields)
  (set-managed-updater-snapshot!
   u (let loop ([state (managed-updater-snapshot u)] [fields fields])
       (if (null? fields) state
           (loop (hash-set state (car fields) (cadr fields)) (cddr fields))))))

(define (managed-busy? u)
  (member (hash-ref (managed-updater-snapshot u) 'phase)
          '("checking" "downloading" "installing")))

(define (managed-error! u e)
  (call-with-semaphore (managed-updater-lock u)
    (lambda ()
      (managed-publish! u 'phase "error" 'message (exn-message e))))
  (raise e))

;; Check and download are synchronous in this first layer: applications may
;; run them on a worker thread and poll the immutable state. Cancellation and
;; watchdog ownership will be added above this layer, not inside verification.
(define (managed-updater-check! u)
  (call-with-semaphore (managed-updater-lock u)
    (lambda ()
      (when (managed-busy? u)
        (error 'managed-updater-check! "update operation already running"))
      (set-managed-updater-candidate! u #f)
      (managed-publish! u 'phase "checking" 'percent 0 'message #f
                        'availableVersion #f 'downloadedPath #f)))
  (with-handlers ([exn? (lambda (e) (managed-error! u e))])
    (define config (managed-updater-config u))
    (define candidate
      (select-update config
        (fetch-update-manifest (managed-updater-manifest-url u)
                               (updater-config-public-key config)
                               #:key-id (updater-config-expected-key-id config))))
    (call-with-semaphore (managed-updater-lock u)
      (lambda ()
        (set-managed-updater-candidate! u candidate)
        (managed-publish! u 'phase (if candidate "available" "up-to-date")
                          'availableVersion
                          (and candidate (update-manifest-version
                                          (update-candidate-manifest candidate))))))
    candidate))

;; Reserve an operation under the lock before starting a worker, so a
;; second caller cannot race the worker's first instruction.
(define (managed-reserve-download! u who)
  (when (managed-busy? u)
    (error who "update operation already running"))
  (define candidate (managed-updater-candidate u))
  (unless candidate (error who "no authenticated update candidate"))
  (managed-publish! u 'phase "downloading" 'percent 0
                    'message #f 'downloadedPath #f)
  candidate)

(define (managed-run-download! u candidate)
  (with-handlers ([exn:break?
                   (lambda (e)
                     (call-with-semaphore (managed-updater-lock u)
                       (lambda ()
                         (managed-publish! u 'phase "cancelled" 'message #f)))
                     #f)]
                  [exn? (lambda (e) (managed-error! u e))])
    (define destination ((managed-updater-destination u) candidate))
    (define total (update-artifact-size (update-candidate-artifact candidate)))
    (define downloaded
      (download-update (managed-updater-config u) candidate destination
        #:progress
        (lambda (n)
          (call-with-semaphore (managed-updater-lock u)
            (lambda ()
              (managed-publish! u 'percent
                                (if (zero? total) 0 (min 99 (quotient (* n 100) total)))))))))
    ;; Do not interrupt an installation adapter after it begins committing
    ;; changes. Cancellation is supported only during download/verification.
    (parameterize-break #f
      (call-with-semaphore (managed-updater-lock u)
        (lambda () (managed-publish! u 'phase "installing")))
      (define final-path ((managed-updater-after-download u) downloaded candidate))
      (unless (path-string? final-path)
        (error 'managed-updater-download! "after-download must return a path"))
      (call-with-semaphore (managed-updater-lock u)
        (lambda ()
          (managed-publish! u 'phase "downloaded" 'percent 100
                            'downloadedPath (path->string (if (path? final-path)
                                                             final-path
                                                             (string->path final-path))))))
      final-path)))

(define (managed-updater-download! u)
  (define candidate
    (call-with-semaphore (managed-updater-lock u)
      (lambda ()
        (define c (managed-reserve-download! u 'managed-updater-download!))
        (set-managed-updater-worker! u #f)
        c)))
  (managed-run-download! u candidate))

(define (managed-updater-start-download! u)
  (call-with-semaphore (managed-updater-lock u)
    (lambda ()
      (define candidate (managed-reserve-download! u 'managed-updater-start-download!))
      ;; The worker waits for the lock once before entering its work. Its
      ;; exception handlers are installed before the caller can cancel it.
      (define worker
        (thread
         (lambda ()
           (with-handlers ([exn:break?
                            (lambda (_)
                              (call-with-semaphore (managed-updater-lock u)
                                (lambda () (managed-publish! u 'phase "cancelled"))))]
                           [exn:fail? void])
             (call-with-semaphore (managed-updater-lock u) void)
             (managed-run-download! u candidate)))))
      (set-managed-updater-worker! u worker)
      worker)))

(define (managed-updater-wait u [timeout #f])
  (define worker
    (call-with-semaphore (managed-updater-lock u)
      (lambda () (managed-updater-worker u))))
  (if worker
      (and (if timeout (sync/timeout timeout worker) (sync worker)) #t)
      #t))

(define (managed-updater-cancel! u)
  (call-with-semaphore (managed-updater-lock u)
    (lambda ()
      (define worker (managed-updater-worker u))
      (and worker
           (equal? (hash-ref (managed-updater-snapshot u) 'phase) "downloading")
           (begin (break-thread worker) #t)))))

(define (make-install-plan candidate
                           downloaded-path
                           #:backup-path [backup-path #f]
                           #:install install
                           #:restart [restart void]
                           #:rollback [rollback void])
  (unless (procedure? install)
    (raise-argument-error 'make-install-plan "procedure?" install))
  (unless (procedure? restart)
    (raise-argument-error 'make-install-plan "procedure?" restart))
  (unless (procedure? rollback)
    (raise-argument-error 'make-install-plan "procedure?" rollback))
  (install-plan candidate downloaded-path backup-path install restart rollback))

;; Atomic replacement strategy for portable artifacts (files or directories,
;; including a macOS .app bundle). The previous target moves aside to the
;; backup path, the staged copy takes its place, and rollback restores the
;; backup. Staging happens under a sibling name so a failed copy never touches
;; the installed target.
(define (file-or-directory-exists? path)
  (or (file-exists? path) (directory-exists? path)))

(define (make-replace-install-plan candidate
                                   downloaded-path
                                   target-path
                                   #:backup-path
                                   [backup-path (path-add-extension target-path #".rollback")]
                                   #:restart [restart void])
  (define staging (path-add-extension target-path #".installing"))
  (define moved-old? #f)
  (define installed? #f)
  (define (install source)
    (when (file-or-directory-exists? staging)
      (delete-directory/files staging))
    (if (directory-exists? source)
        (copy-directory/files source staging)
        (copy-file source staging #t))
    (when (file-or-directory-exists? target-path)
      (when (file-or-directory-exists? backup-path)
        (delete-directory/files backup-path))
      (rename-file-or-directory target-path backup-path #t)
      (set! moved-old? #t))
    (rename-file-or-directory staging target-path #t)
    (set! installed? #t))
  (define (rollback)
    ;; Only remove a target this plan installed; a failure before the swap
    ;; leaves the original target untouched.
    (when installed?
      (when (file-or-directory-exists? target-path)
        (delete-directory/files target-path))
      (set! installed? #f))
    (when moved-old?
      (rename-file-or-directory backup-path target-path #t)
      (set! moved-old? #f))
    (when (file-or-directory-exists? staging)
      (delete-directory/files staging)))
  (make-install-plan candidate
                     downloaded-path
                     #:backup-path backup-path
                     #:install install
                     #:restart restart
                     #:rollback rollback))

(define (execute-install-plan! plan)
  (unless (install-plan? plan)
    (raise-argument-error 'execute-install-plan! "install-plan?" plan))
  (with-handlers ([exn:fail? (lambda (error)
                               (when (update-manifest-rollback-allowed?
                                      (update-candidate-manifest (install-plan-candidate plan)))
                                 ((install-plan-rollback plan)))
                               (raise error))])
    ((install-plan-install plan) (install-plan-downloaded-path plan))
    ((install-plan-restart plan))))
