#lang racket/base

(require rackunit
         (only-in file/sha1 hex-string->bytes)
         "../glaze/managed-update/crypto.rkt"
         racket/file)

;; RFC 8032 test vector 1, with deployed PKCS#8/SPKI DER wrappers.
(define seed (hex-string->bytes "9d61b19deffd5a60ba844af492ec2cc444449c5697b326919703bac031cae7f60"))
(define public (hex-string->bytes "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"))
(define expected
  (hex-string->bytes
   (string-append "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155"
                  "5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b")))
(define public-key
  (bytes->ed25519-public-key
   (bytes-append (hex-string->bytes "302a300506032b6570032100") public)))
(define private-file (make-temporary-file "glaze-update-key-~a.der"))
(dynamic-wind
 void
 (lambda ()
   (call-with-output-file private-file
     #:exists 'truncate
     #:mode 'binary
     (lambda (out)
       (write-bytes (bytes-append (hex-string->bytes "302e020100300506032b657004220420") seed)
                    out)))
   (define private-key (read-ed25519-private-key private-file))
   (check-equal? (ed25519-sign private-key #"") expected)
   (check-true (ed25519-verify public-key #"" expected))
   (check-false (ed25519-verify public-key #"changed" expected))
   (check-false (ed25519-verify public-key #"" #"invalid"))
   (check-exn exn:fail? (lambda () (bytes->ed25519-public-key #"invalid"))))
 (lambda () (delete-file private-file)))
