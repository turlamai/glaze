#lang racket/base

;; The page-callable appearance setter (glaze#266): run-app registers
;; POST glaze/appearance unless #:appearance-route? #f; the handler
;; validates the mode, applies it to every open window (none here, so
;; nothing to refuse) and records it for windows opened later. The route
;; also has to reach the generated api.js under its JS name on both
;; transports.

(require json
         rackunit
         racket/string
         (only-in web-server/http/response-structs response? response-code)
         glaze/api
         glaze/app
         glaze/bridge
         (only-in glaze/private/bridge-dispatch synthetic-request)
         glaze/private/native-client)

(define route (appearance-route #f))
(check-equal? (route-method route) 'POST)
(check-equal? (route-segments route) '("glaze" "appearance"))
(check-equal? (route->js-name (route-segments route)) "glazeAppearance")

;; A product that already owns this path can opt out; the path is a constant
;; so the product and the test agree on it.
(check-equal? appearance-route-path "glaze/appearance")

(define (call-handler body-bytes)
  ((route-handler route) (synthetic-request 'POST "glaze/appearance" body-bytes)))

(define ok (call-handler (jsexpr->bytes (hasheq 'mode "dark"))))
(check-true (hash? ok))
(check-equal? (hash-ref ok 'ok) #t)
(check-equal? (hash-ref ok 'appearance) 'dark)
(check-equal? (hash-ref ok 'refused) '() "no window is open, so nothing is refused")

;; The system spelling is accepted too; it is what a page asks for when it
;; stops pinning a theme.
(check-equal? (hash-ref (call-handler #" {\"mode\":\"system\"} ") 'appearance) 'system)
(define bad (call-handler (jsexpr->bytes (hasheq 'mode "beige"))))
(check-true (response? bad) "an unknown mode is a 400 response, not a 500")
(check-equal? (response-code bad) 400)
(check-true (response? (call-handler #"{}")) "a body without mode is a 400 response")

;; set-app-appearance! validates before touching anything.
(check-exn exn:fail:contract? (lambda () (set-app-appearance! #f 'beige)))

;; The native twin of api.js (served from glaze://app/glaze/api.js) derives
;; the same JS name from the route; the HTTP api.js uses route->js-name too.
(check-true (string-contains? (native-api-client-js (list route)) "glazeAppearance"))
