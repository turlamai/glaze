#lang racket/base

(require keel/semver
         (prefix-in wb: waybill/channel))

(provide semver?
         semver-compare
         semver<?
         semver<=?
         semver=?
         semver>=?
         semver>?
         valid-update-channel?
         channel-accepts-version?)

;; Keel owns SemVer validation and precedence; Waybill owns channel policy.
(define valid-update-channel? wb:valid-update-channel?)

(define channel-accepts-version? wb:channel-accepts-version?)
