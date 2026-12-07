#lang racket/base

;; Keep private lifecycle regressions in the owning module while making
;; them part of the ordinary raco test glaze-test/ release suite.
(require (submod glaze/app test))
