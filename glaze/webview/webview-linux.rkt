#lang racket/base

;; Linux WebView backend using Racket's ffi/unsafe (no compiler required).
;;
;; Creates a GtkWindow containing a WebKitWebView and loads the given URL.
;; Requires libwebkit2gtk-4.1 (+ libgtk-3, libglib-2.0, libgobject-2.0) at
;; runtime; falls back to the stub (via the dispatcher) when absent.
;;
;; STATUS (Phase 3, in progress): structurally complete — mirrors the
;; verified macOS backend's design — but NOT locally verified (no Linux
;; dev host here; CI compiles it and exercises what a headless session
;; allows). Known-good pattern applied:
;;
;;   - gtk_main must NEVER be called from Racket: it is a blocking FFI call
;;     and would freeze every Racket thread (Racket threads share one OS
;;     thread). Instead a pump thread iterates the shared GLib main context
;;     with g_main_context_iteration(NULL, FALSE) and sleeps between
;;     iterations — the same discipline as the macOS runMode pump.
;;   - on-close is delivered via the GtkWidget "destroy" signal; the
;;     callback is kept alive in a registry keyed by the window pointer
;;     (same idea as the macOS windowWillClose: delegate registry).
;;
;; FFI notes:
;;   - g_signal_connect_data's GCallback must be created with function-ptr
;;     and kept alive forever (GTK stores the raw pointer).

;; Foreign-library discovery lives in ../ffi-discovery.rkt (multiarch
;; fallbacks + never-raise + reported reason). Keep the version candidates
;; explicit per library even when all families currently agree.
(require ffi/unsafe
         ffi/unsafe/atomic
         racket/async-channel
         racket/file
         racket/list
         racket/path
         racket/string
         "../ffi-discovery.rkt"
         "../native-transport.rkt"
         "../tray/tray-protocol.rkt"
         "../private/id-allocator.rkt"
         "../private/png.rkt")

(provide open-webview
         supported?
         native-csp-supported?
         close
         navigate
         title
         url
         capture!
         set-title!
         set-appearance!
         eval-js!
         set-size!
         set-fullscreen!
         geometry
         set-geometry!
         screen-area
         focus!
         set-menu!
         closed?
         lin:webview?)

;; Racket's ffi-lib misses the Debian/Ubuntu multiarch dirs on some hosts
;; (dlopen wrapper search path), so try the bare soname first and then
;; common absolute locations — shared with the other backends via
;; ../ffi-discovery.rkt.
(define try-ffi-lib ffi-lib*)

(define gtk-lib (try-ffi-lib "gtk-3" '("0")))
(define webkit-41-lib (try-ffi-lib "webkit2gtk-4.1" '("0")))
(define webkit-lib (or webkit-41-lib (try-ffi-lib "webkit2gtk-4.0" '("37"))))
;; WebKitGTK 4.1 uses libsoup 3; 4.0 uses libsoup 2. Never mix them.
(define soup-lib
  (and webkit-lib
       (if webkit-41-lib
           (try-ffi-lib "soup-3.0" '("0"))
           (try-ffi-lib "soup-2.4" '("1")))))
(define glib-lib (try-ffi-lib "glib-2.0" '("0")))
(define gobject-lib (try-ffi-lib "gobject-2.0" '("0")))

(define (maybe-bind lib name type)
  (and lib (get-ffi-obj name lib type (lambda () #f))))

(define gtk_init (maybe-bind gtk-lib "gtk_init" (_fun _pointer _pointer -> _void)))
(define gtk_window_new (maybe-bind gtk-lib "gtk_window_new" (_fun _int -> _pointer)))
(define gtk_window_set_title
  (maybe-bind gtk-lib "gtk_window_set_title" (_fun _pointer _string -> _void)))
(define gtk_window_set_default_size
  (maybe-bind gtk-lib "gtk_window_set_default_size" (_fun _pointer _int _int -> _void)))
(define gtk_window_resize (maybe-bind gtk-lib "gtk_window_resize" (_fun _pointer _int _int -> _void)))
(define gtk_window_get_position
  (maybe-bind gtk-lib "gtk_window_get_position" (_fun _pointer _pointer _pointer -> _void)))
(define gtk_window_get_size
  (maybe-bind gtk-lib "gtk_window_get_size" (_fun _pointer _pointer _pointer -> _void)))
(define gtk_window_move (maybe-bind gtk-lib "gtk_window_move" (_fun _pointer _int _int -> _void)))
(define gtk_window_is_maximized
  (maybe-bind gtk-lib "gtk_window_is_maximized" (_fun _pointer -> _bool)))
(define gtk_container_add (maybe-bind gtk-lib "gtk_container_add" (_fun _pointer _pointer -> _void)))
(define gtk_widget_show_all (maybe-bind gtk-lib "gtk_widget_show_all" (_fun _pointer -> _void)))
(define gtk_widget_destroy (maybe-bind gtk-lib "gtk_widget_destroy" (_fun _pointer -> _void)))
(define webkit_web_view_new (maybe-bind webkit-lib "webkit_web_view_new" (_fun -> _pointer)))
(define webkit_web_view_load_uri
  (maybe-bind webkit-lib "webkit_web_view_load_uri" (_fun _pointer _string -> _void)))
(define webkit_web_view_get_title
  (maybe-bind webkit-lib "webkit_web_view_get_title" (_fun _pointer -> _string)))
(define webkit_web_view_get_uri
  (maybe-bind webkit-lib "webkit_web_view_get_uri" (_fun _pointer -> _string)))
(define webkit_web_view_get_inspector
  (maybe-bind webkit-lib "webkit_web_view_get_inspector" (_fun _pointer -> _pointer)))
(define webkit_web_inspector_show
  (maybe-bind webkit-lib "webkit_web_inspector_show" (_fun _pointer -> _void)))
;; Acceptance-only escape hatch (glaze#143): WebKitGTK media gesture gate.
(define webkit_web_view_get_settings
  (maybe-bind webkit-lib "webkit_web_view_get_settings" (_fun _pointer -> _pointer)))
(define webkit_settings_set_media_playback_requires_user_gesture
  (maybe-bind webkit-lib
              "webkit_settings_set_media_playback_requires_user_gesture"
              (_fun _pointer _bool -> _void)))
(define webkit_settings_get_media_playback_requires_user_gesture
  (maybe-bind webkit-lib
              "webkit_settings_get_media_playback_requires_user_gesture"
              (_fun _pointer -> _bool)))
;; Desktop shell defaults (glaze#266): WebKitGTK has no Ctrl+wheel zoom or
;; selection bubbles to switch off; the two browser-tab behaviours it does
;; have are the swipe back/forward navigation gestures and the default
;; context menu. Gestures are a WebKitSettings property (off by default;
;; set explicitly so an older WebKitGTK cannot re-enable them), the menu is
;; suppressed by answering TRUE to WebKitWebView's "context-menu" signal.
(define webkit_settings_set_enable_back_forward_navigation_gestures
  (maybe-bind webkit-lib
              "webkit_settings_set_enable_back_forward_navigation_gestures"
              (_fun _pointer _bool -> _void)))
;; WebKitWebsitePolicies:autoplay defaults to ALLOW_WITHOUT_SOUND and
;; overrides the settings gesture flag (WebKit bug 167132), so the hatch
;; must relax the per-view website policies too (glaze#147). The varargs
;; constructor is called with its fixed-prefix argument types (string,
;; int, NULL terminator) — same register passing on SysV/AAPCS64.
(define webkit_website_policies_new_with_policies
  (maybe-bind webkit-lib
              "webkit_website_policies_new_with_policies"
              (_fun _string _int _pointer -> _pointer)))
(define webkit_web_view_set_website_policies
  (maybe-bind webkit-lib "webkit_web_view_set_website_policies" (_fun _pointer _pointer -> _void)))
(define webkit_website_policies_unref
  (maybe-bind webkit-lib "webkit_website_policies_unref" (_fun _pointer -> _void)))
(define g_main_context_iteration
  (maybe-bind glib-lib "g_main_context_iteration" (_fun _pointer _bool -> _bool)))
(define g_signal_connect_data
  (maybe-bind gobject-lib
              "g_signal_connect_data"
              (_fun _pointer _string _fpointer _pointer _pointer _uint -> _uintptr)))

;; ---- native transport (docs/architecture.md) ----
;; WebKitGTK shares WKWebView's window.webkit.messageHandlers JS API, so the
;; bootstrap's webkit branch works unchanged; scheme resources go through
;; webkit_web_context_register_uri_scheme on the default context (shared
;; per process, so the callback dispatches per webview), and deliveries use
;; webkit_web_view_evaluate_javascript from the window's pump thread.
(define gio-lib (try-ffi-lib "gio-2.0" '("0")))
(define jsc-lib
  (or (try-ffi-lib "javascriptcoregtk-4.1" '("0")) (try-ffi-lib "javascriptcoregtk-4.0" '("37"))))
(define webkit_web_view_new_with_user_content_manager
  (maybe-bind webkit-lib "webkit_web_view_new_with_user_content_manager" (_fun _pointer -> _pointer)))
(define webkit_user_content_manager_new
  (maybe-bind webkit-lib "webkit_user_content_manager_new" (_fun -> _pointer)))
(define webkit_user_content_manager_register_script_message_handler
  (maybe-bind webkit-lib
              "webkit_user_content_manager_register_script_message_handler"
              (_fun _pointer _string -> _void)))
(define webkit_user_script_new
  (maybe-bind webkit-lib
              "webkit_user_script_new"
              (_fun _string _int _int _pointer _pointer -> _pointer)))
(define webkit_user_content_manager_add_script
  (maybe-bind webkit-lib "webkit_user_content_manager_add_script" (_fun _pointer _pointer -> _void)))
(define webkit_user_script_unref
  (maybe-bind webkit-lib "webkit_user_script_unref" (_fun _pointer -> _void)))
(define webkit_web_context_get_default
  (maybe-bind webkit-lib "webkit_web_context_get_default" (_fun -> _pointer)))
(define webkit_web_context_register_uri_scheme
  (maybe-bind webkit-lib
              "webkit_web_context_register_uri_scheme"
              (_fun _pointer _string _fpointer _pointer _pointer -> _void)))
(define webkit_uri_scheme_request_get_uri
  (maybe-bind webkit-lib "webkit_uri_scheme_request_get_uri" (_fun _pointer -> _string)))
(define webkit_uri_scheme_request_get_web_view
  (maybe-bind webkit-lib "webkit_uri_scheme_request_get_web_view" (_fun _pointer -> _pointer)))
(define webkit_uri_scheme_request_finish
  (maybe-bind webkit-lib
              "webkit_uri_scheme_request_finish"
              (_fun _pointer _pointer _int64 _string -> _void)))
(define g_memory_input_stream_new_from_data
  (maybe-bind gio-lib
              "g_memory_input_stream_new_from_data"
              (_fun _pointer _uintptr _pointer -> _pointer)))
;; WebKitGTK 2.36+ response API; optional for legacy no-policy apps.
(define webkit_uri_scheme_response_new
  (maybe-bind webkit-lib "webkit_uri_scheme_response_new" (_fun _pointer _int64 -> _pointer)))
(define webkit_uri_scheme_response_set_content_type
  (maybe-bind webkit-lib
              "webkit_uri_scheme_response_set_content_type"
              (_fun _pointer _string -> _void)))
(define webkit_uri_scheme_response_set_http_headers
  (maybe-bind webkit-lib
              "webkit_uri_scheme_response_set_http_headers"
              (_fun _pointer _pointer -> _void)))
(define webkit_uri_scheme_request_finish_with_response
  (maybe-bind webkit-lib
              "webkit_uri_scheme_request_finish_with_response"
              (_fun _pointer _pointer -> _void)))
(define soup_message_headers_new
  (maybe-bind soup-lib "soup_message_headers_new" (_fun _int -> _pointer)))
(define soup_message_headers_append
  (maybe-bind soup-lib "soup_message_headers_append" (_fun _pointer _string _string -> _void)))
(define g_object_unref (maybe-bind gobject-lib "g_object_unref" (_fun _pointer -> _void)))
(define g_bytes_new (maybe-bind glib-lib "g_bytes_new" (_fun _bytes _uintptr -> _pointer)))
(define g_bytes_unref (maybe-bind glib-lib "g_bytes_unref" (_fun _pointer -> _void)))
(define g_memory_input_stream_new_from_bytes
  (maybe-bind gio-lib "g_memory_input_stream_new_from_bytes" (_fun _pointer -> _pointer)))

(define (native-csp-supported?)
  (and webkit_uri_scheme_response_new
       webkit_uri_scheme_response_set_content_type
       webkit_uri_scheme_response_set_http_headers
       webkit_uri_scheme_request_finish_with_response
       soup_message_headers_new
       soup_message_headers_append
       g_object_unref
       g_bytes_new
       g_bytes_unref
       g_memory_input_stream_new_from_bytes
       #t))

(define (finish-csp-response! request mime data csp-headers)
  ;; GBytes copies the Racket buffer so asynchronous WebKit reads never
  ;; depend on the lifetime of a managed Racket byte string.
  (define bytes (g_bytes_new data (bytes-length data)))
  (define stream (g_memory_input_stream_new_from_bytes bytes))
  (g_bytes_unref bytes)
  (define response (webkit_uri_scheme_response_new stream (bytes-length data)))
  (g_object_unref stream)
  (unless response
    (error 'finish-csp-response! "could not allocate WebKit response"))
  (webkit_uri_scheme_response_set_content_type response (bytes->string/utf-8 mime))
  (define headers (soup_message_headers_new 1)) ; SOUP_MESSAGE_HEADERS_RESPONSE
  ;; set_http_headers replaces the response header collection. Include the
  ;; media type in that collection as well as in the response's MIME field:
  ;; nosniff otherwise risks rejecting the JavaScript resource.
  (soup_message_headers_append headers "Content-Type" (bytes->string/utf-8 mime))
  (soup_message_headers_append headers "X-Content-Type-Options" "nosniff")
  (for ([entry (in-list csp-headers)])
    (soup_message_headers_append headers (car entry) (cdr entry)))
  ;; set_http_headers takes ownership; finish_with_response borrows response.
  (webkit_uri_scheme_response_set_http_headers response headers)
  (webkit_uri_scheme_request_finish_with_response request response)
  (g_object_unref response))

(define webkit_web_view_evaluate_javascript
  (maybe-bind webkit-lib
              "webkit_web_view_evaluate_javascript"
              (_fun _pointer _string _intptr _string _string _pointer _pointer _pointer -> _void)))
(define webkit_javascript_result_get_js_value
  (maybe-bind webkit-lib "webkit_javascript_result_get_js_value" (_fun _pointer -> _pointer)))
(define jsc_value_is_string (maybe-bind jsc-lib "jsc_value_is_string" (_fun _pointer -> _bool)))
(define jsc_value_to_string (maybe-bind jsc-lib "jsc_value_to_string" (_fun _pointer -> _string)))

(struct lin:webview
        (window webview
                [url #:mutable]
                closed?-box
                normal-geometry-box
                [thread #:mutable]
                [deliver-queue #:mutable])
  #:transparent)

(define (unsupported-reason)
  ;; Human-readable diagnostics for a failed probe: the missing component
  ;; list plus why dlopen refused the first missing library (dependency
  ;; resolution failures otherwise stay invisible).
  (define components
    `((os . ,(eq? (system-type 'os) 'unix))
      (gtk-lib . ,(and gtk-lib #t))
      (webkit-lib . ,(and webkit-lib #t))
      (gtk_init . ,(and gtk_init #t))
      (gtk_window_new . ,(and gtk_window_new #t))
      (webkit_web_view_new . ,(and webkit_web_view_new #t))
      (webkit_web_view_load_uri . ,(and webkit_web_view_load_uri #t))
      (g_main_context_iteration . ,(and g_main_context_iteration #t))
      (g_signal_connect_data . ,(and g_signal_connect_data #t))))
  (cond
    [(andmap cdr components) #f]
    [else
     (string-append "missing: "
                    (string-join (for/list ([c (in-list components)]
                                            #:unless (cdr c))
                                   (symbol->string (car c)))
                                 ", ")
                    (if gtk-lib
                        ""
                        (format "; gtk-3 load error: ~a"
                                (with-handlers ([exn:fail? exn-message])
                                  (ffi-lib "/lib/x86_64-linux-gnu/libgtk-3.so.0")
                                  "loaded"))))]))

;; A pure probe: tests and callers may poll freely; the diagnostics ride
;; open-webview's failure path instead of this function's stderr.
(define (supported?)
  (not (unsupported-reason)))

;; window-pointer -> on-close thunk registry (GTK "destroy" callback side).
;; Consume the callback once, before calling application code, so a closed
;; window does not retain its transport or user closure through this table.
(define close-callbacks (make-hasheq))
(define callbacks-sema (make-semaphore 1))
;; Callback function pointers must outlive the connection.
(define callback-ptrs '())

(define (connect-on-close! window on-close)
  (define (on-destroy widget data)
    (define key (cast widget _pointer _uintptr))
    (define proc
      (call-with-semaphore callbacks-sema
                           (lambda ()
                             (define callback (hash-ref close-callbacks key #f))
                             (hash-remove! close-callbacks key)
                             callback)))
    (when (procedure? proc)
      (proc)))
  (define cptr (function-ptr on-destroy (_fun _pointer _pointer -> _void)))
  (set! callback-ptrs (cons cptr callback-ptrs))
  (call-with-semaphore callbacks-sema
                       (lambda ()
                         (hash-set! close-callbacks (cast window _pointer _uintptr) on-close)))
  (g_signal_connect_data window "destroy" cptr #f #f 0))

;; webview pointer -> wiring (scheme callback dispatch: the default web
;; context is process-wide, so the per-window public dir is resolved from
;; the requesting webview); ucm pointer -> wiring (script messages).
(struct native-wiring (transport env) #:transparent)
(define native-wirings (make-hasheq))
(define scheme-registered? #f)
(define native-wirings-sema (make-semaphore 1))

(define (native-wiring-put! key wiring)
  (call-with-semaphore native-wirings-sema (lambda () (hash-set! native-wirings key wiring))))

(define (native-wiring-remove! key)
  (call-with-semaphore native-wirings-sema (lambda () (hash-remove! native-wirings key))))

(define (native-wiring-for-webview! view)
  (call-with-semaphore native-wirings-sema
                       (lambda () (hash-ref native-wirings (cast view _pointer _uintptr) #f))))

;; URI-scheme callback: (request, user_data). Serves synchronously —
;; webkit_uri_scheme_request_finish inside the callback is the documented
;; pattern, and the resources are fast local files.
(define (native-scheme-callback request _user-data)
  (define view
    (and webkit_uri_scheme_request_get_web_view (webkit_uri_scheme_request_get_web_view request)))
  (define wiring (and view (native-wiring-for-webview! view)))
  (define (finish-empty! mime)
    (when (and webkit_uri_scheme_request_finish g_memory_input_stream_new_from_data)
      (webkit_uri_scheme_request_finish request
                                        (g_memory_input_stream_new_from_data #f 0 #f)
                                        0
                                        mime)))
  (define (serve!)
    (unless wiring
      (error 'native-scheme-callback "no wiring registered for the requesting webview"))
    (define transport (native-wiring-transport wiring))
    (define segments (native-scheme-segments (webkit_uri_scheme_request_get_uri request)))
    (define-values (mime data)
      (cond
        [(not segments) (values #"text/plain; charset=utf-8" #"Not found")]
        [(equal? segments '("glaze" "api.js"))
         (native-transport-count-resource! transport)
         (values #"application/javascript; charset=utf-8"
                 (string->bytes/utf-8 (native-api-client-js (native-transport-routes transport))))]
        [(equal? segments '("glaze" "api.d.ts"))
         (native-transport-count-resource! transport)
         (values #"application/typescript; charset=utf-8"
                 (string->bytes/utf-8 (generate-api-declarations
                                       (native-transport-routes transport))))]
        ;; The bridge surface (/glaze/*) is message-handler-only; never
        ;; fall back to index.html for it.
        [(and (pair? segments) (string=? (first segments) "glaze"))
         (values #"text/plain; charset=utf-8" #"Not found")]
        [else
         (define-values (m d) (static-resource (native-transport-public-dir transport) segments))
         (if m
             (begin
               (native-transport-count-resource! transport)
               (values m d))
             (values #"text/plain; charset=utf-8" #"Not found"))]))
    (define csp-headers (native-transport-csp-headers transport))
    (if (null? csp-headers)
        (webkit_uri_scheme_request_finish
         request
         (g_memory_input_stream_new_from_data data (bytes-length data) #f)
         (bytes-length data)
         (bytes->string/utf-8 mime))
        (finish-csp-response! request mime data csp-headers)))
  (with-handlers ([exn:fail? (lambda (e)
                               ((current-glaze-error-reporter) e "glz1:scheme")
                               (finish-empty! "text/plain"))])
    (serve!)))

;; "script-message-received::glz1" callback: (ucm, js_result, user_data).
(define (native-message-callback transport js-result)
  ;; The per-window signal closure owns the transport. No semaphore or
  ;; scheduler operation may run on the WebKitGTK FFI callback stack.
  ;; Do not look up the UCM under native-wirings-sema here: a contended
  ;; semaphore can deschedule Racket while the callback is atomic.
  (with-handlers ([exn:fail? (lambda (e) ((current-glaze-error-reporter) e "glz1:linux"))])
    (define value (webkit_javascript_result_get_js_value js-result))
    (when (and value (jsc_value_is_string value))
      (define text (jsc_value_to_string value))
      (when (string? text)
        (native-transport-message-deferred! transport text)))))

;; Queue message data only; never retain a borrowed WebKit pointer in a
;; delivery. GTK destroy may run during the preceding main-context iteration.
(define (drain-deliveries! wv)
  (define queue (lin:webview-deliver-queue wv))
  (let loop ()
    (define js (and queue (async-channel-try-get queue)))
    (when js
      (unless (unbox (lin:webview-closed?-box wv))
        (with-handlers ([exn:fail? (lambda (_) (void))])
          ;; A pair is a webview-eval! script; a string is a GLZ1 delivery.
          (define script (if (pair? js) (cdr js) (native-delivery-js js)))
          (webkit_web_view_evaluate_javascript (lin:webview-webview wv)
                                               script
                                               -1
                                               #f
                                               #f
                                               #f
                                               #f
                                               #f)))
      (loop))))

(define (pump-loop wv transport)
  (let loop ()
    (unless (unbox (lin:webview-closed?-box wv))
      ;; Non-blocking iteration of the shared default main context (the one
      ;; gtk_init installed); FALSE = don't block waiting for events.
      (g_main_context_iteration #f #f)
      ;; This loop only owns the default context. A backend that needs its
      ;; own GLib main context (now-playing on Linux, glaze#157) registers
      ;; its objects under that context and pumps it on its own thread;
      ;; iterating it from here would dispatch the same callbacks from two
      ;; Racket threads.
      ;; Racket 9.0 can leave atomic mode set after an iteration that
      ;; dispatched FFI callbacks; drop it outside the foreign frame so the
      ;; rest of the loop (and the scheduler) keeps working.
      (when (in-atomic-mode?)
        (end-atomic))
      ;; Signal callbacks only stash GLZ1 payloads; moving them into the
      ;; dispatcher must happen after the foreign stack has unwound.
      (when (and transport (not (unbox (lin:webview-closed?-box wv))))
        (for ([raw (in-list (native-transport-take-deferred! transport))]
              #:break (unbox (lin:webview-closed?-box wv)))
          (native-transport-message! transport raw)))
      (drain-deliveries! wv)
      (unless (or (unbox (lin:webview-closed?-box wv))
                  (and gtk_window_is_maximized (gtk_window_is_maximized (lin:webview-window wv))))
        (define current (raw-geometry wv))
        (when current
          (set-box! (lin:webview-normal-geometry-box wv) current)))
      ;; Mandatory scheduler yield — same reasoning as the macOS pump.
      (sleep 0.005)
      (loop))))

(define (open-webview url
                      #:title [title "Glaze"]
                      #:width [width 1024]
                      #:height [height 768]
                      #:devtools? [devtools? #f]
                      #:appearance [appearance 'system]
                      #:native-transport [native-transport #f]
                      #:on-close [on-close (lambda () (void))])
  (unless (eq? appearance 'system)
    (error 'open-webview "per-window GTK appearance override unavailable"))
  (unless (supported?)
    (fprintf (current-error-port) "[glaze-linux-webview] ~a\n" (unsupported-reason))
    (error 'open-webview "Linux WebView backend not available"))
  (when native-transport
    (unless (and native-transport? native-transport)
      (raise-argument-error 'open-webview "native-transport?" native-transport))
    (when (and (pair? (native-transport-csp-headers native-transport)) (not (native-csp-supported?)))
      (error 'open-webview "native CSP requires WebKitGTK response APIs and matching libsoup"))
    ;; The native transport needs the scheme registration, the user content
    ;; manager, and evaluate_javascript; fail before any window exists.
    (unless (and webkit_web_view_new_with_user_content_manager
                 webkit_user_content_manager_new
                 webkit_user_content_manager_register_script_message_handler
                 webkit_user_script_new
                 webkit_user_content_manager_add_script
                 webkit_web_context_get_default
                 webkit_web_context_register_uri_scheme
                 webkit_uri_scheme_request_get_uri
                 webkit_uri_scheme_request_get_web_view
                 webkit_uri_scheme_request_finish
                 g_memory_input_stream_new_from_data
                 webkit_web_view_evaluate_javascript
                 webkit_javascript_result_get_js_value
                 jsc_value_is_string
                 jsc_value_to_string)
      (error 'open-webview "the native transport needs WebKitGTK 2.40+ APIs which are unavailable")))
  (define (show-devtools-later!)
    ;; The inspector window needs the webview realized; retry briefly.
    (thread (lambda ()
              (let retry ([deadline (+ (current-inexact-milliseconds) 3000)])
                (define insp
                  (and webkit_web_view_get_inspector (webkit_web_view_get_inspector webview)))
                (cond
                  [(and insp webkit_web_inspector_show) (webkit_web_inspector_show insp)]
                  [(> (current-inexact-milliseconds) deadline) (void)]
                  [else
                   (sleep 0.1)
                   (retry deadline)])))))
  (gtk_init #f #f)
  ;; Native transport: the glaze:// scheme must be registered on the web
  ;; context BEFORE the first webview that uses it spins up its web
  ;; process. The callback dispatches per requesting webview, so the
  ;; per-window wiring can be registered afterwards.
  (when native-transport
    ;; The glaze scheme lives on the process-wide default web context:
    ;; register it once. A second registration is a GTK CRITICAL and the
    ;; first callback already dispatches per requesting webview anyway.
    (unless scheme-registered?
      (define scheme-cptr (function-ptr native-scheme-callback (_fun _pointer _pointer -> _void)))
      (set! callback-ptrs (cons scheme-cptr callback-ptrs))
      (webkit_web_context_register_uri_scheme (webkit_web_context_get_default)
                                              "glaze"
                                              scheme-cptr
                                              #f
                                              #f)
      (set! scheme-registered? #t)
      (fprintf (current-error-port) "[glaze-linux-webview] glaze scheme registered\n")))
  (define window (gtk_window_new 0)) ; GTK_WINDOW_TOPLEVEL = 0
  (gtk_window_set_title window title)
  (gtk_window_set_default_size window width height)
  ;; Native transport: a dedicated user content manager carries the glz1
  ;; script message handler, and the webview must be created WITH it
  ;; (post-hoc attachment is not a WebKitGTK API).
  (define ucm #f)
  (define webview
    (if native-transport
        (let ()
          (set! ucm (webkit_user_content_manager_new))
          (webkit_user_content_manager_register_script_message_handler ucm "glz1")
          ;; The bootstrap must be injected at document start (WKUserScript /
          ;; AddScriptToExecuteOnDocumentCreated equivalents live here on
          ;; this platform; without it __glz1 is missing and the page never
          ;; posts a single message).
          (define user-script
            (webkit_user_script_new native-bootstrap-js
                                    0 ; WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START
                                    2 ; WEBKIT_USER_CONTENT_INJECT_ALL_FRAMES
                                    #f
                                    #f))
          (webkit_user_content_manager_add_script ucm user-script)
          (when webkit_user_script_unref
            (webkit_user_script_unref user-script))
          (webkit_web_view_new_with_user_content_manager ucm))
        (webkit_web_view_new)))
  ;; Acceptance-only escape hatch (glaze#143): synthetic-click media
  ;; playback for real-window acceptance harnesses. Default off; shipped
  ;; apps must never set GLAZE_ALLOW_PROGRAMMATIC_PLAYBACK=1.
  (when (equal? (getenv "GLAZE_ALLOW_PROGRAMMATIC_PLAYBACK") "1")
    (when (and webkit_web_view_get_settings webkit_settings_set_media_playback_requires_user_gesture)
      (webkit_settings_set_media_playback_requires_user_gesture (webkit_web_view_get_settings webview)
                                                                #f))
    ;; The website-policies autoplay default (ALLOW_WITHOUT_SOUND) overrides
    ;; the settings flag, so audible synthetic playback needs ALLOW (0) here
    ;; or play() still rejects NotAllowedError (glaze#147).
    (when (and webkit_website_policies_new_with_policies webkit_web_view_set_website_policies)
      (define policies (webkit_website_policies_new_with_policies "autoplay" 0 #f))
      (when policies
        (webkit_web_view_set_website_policies webview policies)
        (when webkit_website_policies_unref
          (webkit_website_policies_unref policies))))
    (when (and webkit_web_view_get_settings webkit_settings_get_media_playback_requires_user_gesture)
      ;; racket/base log-message: glaze/log's log-info takes a glaze-logger,
      ;; not (current-logger), and shadowing it here broke the hatch path
      ;; with a contract violation at webview creation (glaze#149).
      (log-message (current-logger)
                   'info
                   #f
                   (format "glaze linux autoplay hatch: gesture-gate readback=~a"
                           (webkit_settings_get_media_playback_requires_user_gesture
                            (webkit_web_view_get_settings webview))))))
  ;; Unless devtools? keeps the browser behaviour: no swipe navigation, no
  ;; default context menu (the product's own menu stays its own business).
  (unless devtools?
    (when (and webkit_web_view_get_settings webkit_settings_set_enable_back_forward_navigation_gestures)
      (webkit_settings_set_enable_back_forward_navigation_gestures (webkit_web_view_get_settings webview)
                                                                   #f))
    (when g_signal_connect_data
      (define suppress-menu
        (function-ptr (lambda (_view _menu _event _hit _user) #t)
                      (_fun _pointer _pointer _pointer _pointer _pointer -> _bool)))
      (set! callback-ptrs (cons suppress-menu callback-ptrs))
      (g_signal_connect_data webview "context-menu" suppress-menu #f #f 0)))
  (gtk_container_add window webview)
  (webkit_web_view_load_uri webview
                            (if native-transport
                                (native-origin-url url)
                                url))
  (gtk_widget_show_all window)
  (when devtools?
    (show-devtools-later!))

  (define closed? (box #f))
  (connect-on-close! window
                     (lambda ()
                       (set-box! closed? #t)
                       (when native-transport
                         (native-wiring-remove! (cast webview _pointer _uintptr))
                         (native-wiring-remove! (cast ucm _pointer _uintptr))
                         ;; Shutdown joins the transport's threads; blocking
                         ;; the GTK main-loop thread here deadlocks/crashes
                         ;; the process, so it runs on its own thread.
                         (thread (lambda ()
                                   (with-handlers ([exn:fail? (lambda (_) (void))])
                                     (native-transport-shutdown! native-transport)))))
                       (on-close)))

  (define wv (lin:webview window webview url closed? (box #f) #f (make-async-channel #f)))
  (set-box! (lin:webview-normal-geometry-box wv) (raw-geometry wv))
  (when native-transport
    (define wiring (native-wiring native-transport #f))
    (native-wiring-put! (cast webview _pointer _uintptr) wiring)
    (native-wiring-put! (cast ucm _pointer _uintptr) wiring)
    (define msg-cptr
      (function-ptr (lambda (_ucm js-result _user-data)
                      (native-message-callback native-transport js-result))
                    (_fun _pointer _pointer _pointer -> _void)))
    (set! callback-ptrs (cons msg-cptr callback-ptrs))
    (define handler-id (g_signal_connect_data ucm "script-message-received::glz1" msg-cptr #f #f 0))
    (fprintf (current-error-port)
             "[glaze-linux-webview] glz1 signal connected, handler-id=~s ucm-bound?=~s\n"
             handler-id
             (and webkit_user_content_manager_register_script_message_handler #t))
    (native-transport-set-deliver! native-transport
                                   (lambda (js)
                                     (unless (unbox (lin:webview-closed?-box wv))
                                       (async-channel-put (lin:webview-deliver-queue wv) js)))))
  (set-lin:webview-thread! wv (thread (lambda () (pump-loop wv native-transport))))
  wv)

(define (close wv)
  (unless (unbox (lin:webview-closed?-box wv))
    (gtk_widget_destroy (lin:webview-window wv))))

(define (navigate wv url)
  (set-lin:webview-url! wv url)
  (webkit_web_view_load_uri (lin:webview-webview wv) url))

;; Verification APIs. title/uri reflect the committed navigation once
;; WebKitGTK reports it; capture would need gdk_pixbuf plumbing (pending).
(define (title wv)
  (with-handlers ([exn:fail? (lambda (e) #f)])
    (define t (webkit_web_view_get_title (lin:webview-webview wv)))
    (and (non-empty-string? t) t)))

(define (url wv)
  (with-handlers ([exn:fail? (lambda (e) #f)])
    (define u (webkit_web_view_get_uri (lin:webview-webview wv)))
    (and (non-empty-string? u) u)))

;; Window capture via GDK: gdk_pixbuf_get_from_window on the window's
;; GdkWindow, copy pixels, then encode PNG outside GLib.
(define gdk-pixbuf-lib (try-ffi-lib "gdk_pixbuf-2.0" '("0")))
(define gtk_widget_get_window
  (maybe-bind gtk-lib "gtk_widget_get_window" (_fun _pointer -> _pointer)))
;; gdk_pixbuf_get_from_window lives in libgdk-3 (exported via libgtk-3),
;; NOT in libgdk_pixbuf; savev lives in libgdk_pixbuf. width/height must be
;; the real window size — passing -1 (as on macOS CGRectNull) returns NULL.
(define gdk_pixbuf_get_from_window
  (and gtk-lib
       (get-ffi-obj "gdk_pixbuf_get_from_window"
                    gtk-lib
                    (_fun _pointer _int _int _int _int -> _pointer)
                    (lambda () #f))))
(define gdk_window_get_width
  (and gtk-lib (get-ffi-obj "gdk_window_get_width" gtk-lib (_fun _pointer -> _int) (lambda () #f))))
(define gdk_window_get_height
  (and gtk-lib (get-ffi-obj "gdk_window_get_height" gtk-lib (_fun _pointer -> _int) (lambda () #f))))
(define pixbuf-width (maybe-bind gdk-pixbuf-lib "gdk_pixbuf_get_width" (_fun _pointer -> _int)))
(define pixbuf-height (maybe-bind gdk-pixbuf-lib "gdk_pixbuf_get_height" (_fun _pointer -> _int)))
(define pixbuf-stride (maybe-bind gdk-pixbuf-lib "gdk_pixbuf_get_rowstride" (_fun _pointer -> _int)))
(define pixbuf-channels
  (maybe-bind gdk-pixbuf-lib "gdk_pixbuf_get_n_channels" (_fun _pointer -> _int)))
(define pixbuf-depth
  (maybe-bind gdk-pixbuf-lib "gdk_pixbuf_get_bits_per_sample" (_fun _pointer -> _int)))
(define pixbuf-pixels (maybe-bind gdk-pixbuf-lib "gdk_pixbuf_get_pixels" (_fun _pointer -> _pointer)))
(define capture-unref (maybe-bind gobject-lib "g_object_unref" (_fun _pointer -> _void)))

(define (capture! wv [dest #f])
  (and
   (not (unbox (lin:webview-closed?-box wv)))
   gtk_widget_get_window
   gdk_pixbuf_get_from_window
   gdk_window_get_width
   gdk_window_get_height
   pixbuf-width
   pixbuf-height
   pixbuf-stride
   pixbuf-channels
   pixbuf-depth
   pixbuf-pixels
   capture-unref
   (let ([gdkwin (gtk_widget_get_window (lin:webview-window wv))])
     (and gdkwin
          (let ([pixbuf (gdk_pixbuf_get_from_window gdkwin
                                                    0
                                                    0
                                                    (gdk_window_get_width gdkwin)
                                                    (gdk_window_get_height gdkwin))])
            (and pixbuf
                 (let ([snapshot (dynamic-wind void
                                               (lambda ()
                                                 (define width (pixbuf-width pixbuf))
                                                 (define height (pixbuf-height pixbuf))
                                                 (define stride (pixbuf-stride pixbuf))
                                                 (define channels (pixbuf-channels pixbuf))
                                                 (define source (pixbuf-pixels pixbuf))
                                                 (and source
                                                      (= (pixbuf-depth pixbuf) 8)
                                                      (positive? width)
                                                      (positive? height)
                                                      (memv channels '(3 4))
                                                      (>= stride (* width channels))
                                                      (let* ([size (+ (* (sub1 height) stride)
                                                                      (* width channels))]
                                                             [pixels (make-bytes size)])
                                                        (memcpy pixels source size)
                                                        (list width height stride channels pixels))))
                                               (lambda () (capture-unref pixbuf)))])
                   (and snapshot
                        (let ()
                          (define path
                            (if dest
                                (if (string? dest)
                                    (string->path dest)
                                    dest)
                                (make-temporary-file "glaze-capture-~a.png")))
                          (define png
                            (rgb-png-bytes (list-ref snapshot 0)
                                           (list-ref snapshot 1)
                                           (list-ref snapshot 4)
                                           #:stride (list-ref snapshot 2)
                                           #:channels (list-ref snapshot 3)))
                          (call-with-output-file path
                                                 (lambda (out) (write-bytes png out))
                                                 #:exists 'truncate/replace)
                          path)))))))))

;; ---- window controls ----
(define gtk_window_fullscreen (maybe-bind gtk-lib "gtk_window_fullscreen" (_fun _pointer -> _void)))
(define gtk_window_unfullscreen
  (maybe-bind gtk-lib "gtk_window_unfullscreen" (_fun _pointer -> _void)))
(define gtk_window_maximize (maybe-bind gtk-lib "gtk_window_maximize" (_fun _pointer -> _void)))
(define gtk_window_unmaximize (maybe-bind gtk-lib "gtk_window_unmaximize" (_fun _pointer -> _void)))
(define gdk-lib (try-ffi-lib "gdk-3" '("0")))
(define gdk_screen_get_default (maybe-bind gdk-lib "gdk_screen_get_default" (_fun -> _pointer)))
(define gdk_screen_get_width (maybe-bind gdk-lib "gdk_screen_get_width" (_fun _pointer -> _int)))
(define gdk_screen_get_height (maybe-bind gdk-lib "gdk_screen_get_height" (_fun _pointer -> _int)))

;; GTK3 theme preference is process-wide, not per-window.
(define (set-appearance! wv mode)
  (eq? mode 'system))

(define (set-title! wv t)
  (gtk_window_set_title (lin:webview-window wv) t))

;; Run `script` in the page. evaluate_javascript belongs to the GTK thread,
;; so the script is queued for the window's pump; #t means it was queued.
;; #f when the installed WebKitGTK lacks evaluate_javascript or the window
;; is closed.
(define (eval-js! wv script)
  (and webkit_web_view_evaluate_javascript
       (lin:webview-deliver-queue wv)
       (not (unbox (lin:webview-closed?-box wv)))
       (begin (async-channel-put (lin:webview-deliver-queue wv) (cons 'eval script)) #t)))

(define (set-size! wv width height)
  ((or gtk_window_resize gtk_window_set_default_size) (lin:webview-window wv) width height))

(define (set-fullscreen! wv on?)
  (if on?
      (gtk_window_fullscreen (lin:webview-window wv))
      (gtk_window_unfullscreen (lin:webview-window wv))))

(define (raw-geometry wv)
  (and gtk_window_get_position
       gtk_window_get_size
       (let ([x (malloc _int 'atomic)]
             [y (malloc _int 'atomic)]
             [width (malloc _int 'atomic)]
             [height (malloc _int 'atomic)])
         (gtk_window_get_position (lin:webview-window wv) x y)
         (gtk_window_get_size (lin:webview-window wv) width height)
         (list (ptr-ref x _int) (ptr-ref y _int) (ptr-ref width _int) (ptr-ref height _int)))))

(define (geometry wv)
  (define maximized?
    (and gtk_window_is_maximized (gtk_window_is_maximized (lin:webview-window wv)) #t))
  (define current (raw-geometry wv))
  (when (and current (not maximized?))
    (set-box! (lin:webview-normal-geometry-box wv) current))
  (define normal (or (unbox (lin:webview-normal-geometry-box wv)) current))
  (and normal (append normal (list maximized?))))

(define (set-geometry! wv x y width height maximized?)
  (and gtk_window_move
       (begin
         (when gtk_window_unmaximize
           (gtk_window_unmaximize (lin:webview-window wv)))
         (gtk_window_move (lin:webview-window wv) x y)
         ((or gtk_window_resize gtk_window_set_default_size) (lin:webview-window wv) width height)
         (set-box! (lin:webview-normal-geometry-box wv) (list x y width height))
         (when (and maximized? gtk_window_maximize)
           (gtk_window_maximize (lin:webview-window wv)))
         #t)))

(define (screen-area)
  (and gdk_screen_get_default
       gdk_screen_get_width
       gdk_screen_get_height
       (let ([screen (gdk_screen_get_default)])
         (and screen (list 0 0 (gdk_screen_get_width screen) (gdk_screen_get_height screen))))))

(define gtk_window_present (maybe-bind gtk-lib "gtk_window_present" (_fun _pointer -> _pointer)))
(define (focus! wv)
  (gtk_window_present (lin:webview-window wv)))

;; ---- menu bar ----
;; GTK layout change: the webview leaves the window, a vertical GtkBox with
;; a GtkMenuBar on top takes its place. All GTK calls stay on the Racket
;; thread (same discipline as window creation); item activations arrive via
;; the "activate" signal through function pointers kept alive in
;; callback-ptrs.

(define gtk_box_new (maybe-bind gtk-lib "gtk_box_new" (_fun _int _int -> _pointer)))
(define gtk_box_pack_start
  (maybe-bind gtk-lib "gtk_box_pack_start" (_fun _pointer _pointer _bool _bool _int -> _void)))
(define gtk_menu_bar_new (maybe-bind gtk-lib "gtk_menu_bar_new" (_fun -> _pointer)))
(define gtk_menu_new (maybe-bind gtk-lib "gtk_menu_new" (_fun -> _pointer)))
(define gtk_menu_item_new_with_label
  (maybe-bind gtk-lib "gtk_menu_item_new_with_label" (_fun _string -> _pointer)))
(define gtk_separator_menu_item_new
  (maybe-bind gtk-lib "gtk_separator_menu_item_new" (_fun -> _pointer)))
(define gtk_menu_item_set_submenu
  (maybe-bind gtk-lib "gtk_menu_item_set_submenu" (_fun _pointer _pointer -> _void)))
(define gtk_menu_shell_append
  (maybe-bind gtk-lib "gtk_menu_shell_append" (_fun _pointer _pointer -> _void)))
(define gtk_container_remove
  (maybe-bind gtk-lib "gtk_container_remove" (_fun _pointer _pointer -> _void)))

(define menu-callbacks-sema (make-semaphore 1))
(define lin-menu-allocator (make-id-allocator))

(define (set-menu! wv menus)
  (unless (and gtk_box_new
               gtk_menu_bar_new
               gtk_menu_item_new_with_label
               gtk_menu_shell_append
               gtk_menu_item_set_submenu
               gtk_container_remove
               gtk_box_pack_start)
    (error 'set-menu! "GTK menu API unavailable"))
  (define window (lin:webview-window wv))
  (define webview-widget (lin:webview-webview wv))
  (define vbox (gtk_box_new 1 0)) ; GTK_ORIENTATION_VERTICAL = 1
  (define bar (gtk_menu_bar_new))
  (for ([m (in-list menus)])
    (unless (menu? m)
      (error 'set-menu! "expected a menu? value, got: ~a" m))
    (define top (gtk_menu_item_new_with_label (menu-title m)))
    (define submenu (gtk_menu_new))
    (for ([e (in-list (menu-items m))])
      (cond
        [(menu-separator? e) (gtk_menu_shell_append submenu (gtk_separator_menu_item_new))]
        [else
         (define item
           (gtk_menu_item_new_with_label
            (if (menu-item-accel e)
                (format "~a  (~a)" (menu-item-label e) (menu-item-accel e))
                (menu-item-label e))))
         (define thunk (menu-item-action e))
         (define (fire widget data)
           (thunk))
         (define cptr (function-ptr fire (_fun _pointer _pointer -> _void)))
         (set! callback-ptrs (cons cptr callback-ptrs))
         (g_signal_connect_data item "activate" cptr #f #f 0)
         (gtk_menu_shell_append submenu item)]))
    (gtk_menu_item_set_submenu top submenu)
    (gtk_menu_shell_append bar top))
  ;; Re-layout: menubar above the (re-parented) webview.
  (gtk_container_remove window webview-widget)
  (gtk_box_pack_start vbox bar #f #f 0)
  (gtk_box_pack_start vbox webview-widget #t #t 0)
  (gtk_container_add window vbox)
  (gtk_widget_show_all vbox)
  (void))

(define (closed? wv)
  (unbox (lin:webview-closed?-box wv)))
