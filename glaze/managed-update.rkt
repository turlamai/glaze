#lang racket/base

;; Schema-1 signed feed and bounded update lifecycle. Kept separate from
;; glaze/update until feed compatibility and public API convergence are verified.
(require "managed-update/crypto.rkt"
         "managed-update/identity.rkt"
         "managed-update/manifest.rkt"
         "managed-update/platform-adapter.rkt"
         "managed-update/updater.rkt"
         "managed-update/version.rkt"
         "managed-update/managed-updater.rkt")

(provide (all-from-out "managed-update/crypto.rkt"
                       "managed-update/identity.rkt"
                       "managed-update/manifest.rkt"
                       "managed-update/platform-adapter.rkt"
                       "managed-update/updater.rkt"
                       "managed-update/version.rkt"
                       "managed-update/managed-updater.rkt"))
