#lang racket/base

(require (only-in racket/base [sha256-bytes racket-sha256-bytes])
         (only-in file/sha1 bytes->hex-string)
         "crypto-pure.rkt"
         net/base64
         racket/file)

(provide sha256-bytes
         sha256-file
         sha256-file/hex
         read-ed25519-public-key
         read-ed25519-private-key
         bytes->ed25519-public-key
         ed25519-sign
         ed25519-verify
         bytes->base64-string
         base64-string->bytes)

;; Keep the deployed schema-1 key formats without a native crypto provider.
;; The ed25519 package implements RFC 8032; Racket core supplies SHA-256.
(define (bytes->base64-string value)
  (bytes->string/utf-8 (base64-encode value #"")))

(define (base64-string->bytes value)
  (unless (string? value)
    (raise-argument-error 'base64-string->bytes "string?" value))
  (base64-decode (string->bytes/utf-8 value)))

(define (sha256-bytes input)
  (racket-sha256-bytes input))

(define (sha256-file path)
  (call-with-input-file path racket-sha256-bytes #:mode 'binary))

(define (sha256-file/hex path)
  (bytes->hex-string (sha256-file path)))

(define (bytes->ed25519-public-key raw)
  (decode-public-bytes 'bytes->ed25519-public-key raw))

(define (read-ed25519-public-key path)
  (decode-public-bytes 'read-ed25519-public-key (file->bytes path)))

(define (read-ed25519-private-key path)
  (decode-private-bytes 'read-ed25519-private-key (file->bytes path)))

(define (ed25519-sign private-key message)
  (sign private-key message))

(define (ed25519-verify public-key message signature)
  (verify public-key message signature))
