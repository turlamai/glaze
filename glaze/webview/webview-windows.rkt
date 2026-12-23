#lang racket/base

;; Windows WebView backend — pure Racket FFI, no compiler.
;;
;; STATUS (Phase 3): full pipeline — window, WebView2 environment,
;; controller, Navigate, post-open navigate/title/url, and window capture —
;; all against vtable indices verified against the official WebView2 SDK
;; header (Microsoft.Web.WebView2 nupkg, build/native/include/webview2.h).
;;
;; Vtable indices (IUnknown = 0..2):
;;   ICoreWebView2Environment : CreateCoreWebView2Controller = 3
;;   ICoreWebView2Controller  : get_CoreWebView2 = 25, put_Bounds = 6
;;   ICoreWebView2            : get_Settings = 3, get_Source = 4, Navigate = 5,
;;                              get_DocumentTitle = 48, OpenDevToolsWindow = 51
;;   ICoreWebView2Settings    : put_IsZoomControlEnabled = 18,
;;                              put_AreDefaultContextMenusEnabled = 14
;;   ICoreWebView2Settings6   : put_IsPinchZoomEnabled = 30,
;;                              put_IsSwipeNavigationEnabled = 32
;;
;; HISTORY / debugging note: for a long time this backend appeared blocked
;; on a "COM apartment / object lifetime" issue — the ICoreWebView2 obtained
;; from get_CoreWebView2 crashed on ANY vtable access, even AddRef. The real
;; cause was a wrong vtable index: calling slot 3 on the controller invokes
;; get_IsVisible, which writes a BOOL into the out-pointer; reading that
;; back as ICoreWebView2* yields 1 + heap garbage — a non-null pointer to
;; nothing. If you extend this file, verify every new vtable slot against
;; the SDK header, not against "neighboring" interfaces.
;;
;; Object lifetime: retain borrowed callback interfaces and adopt the owned
;; get_CoreWebView2 result. Release each owned reference at teardown, so
;; Navigate / title / url work only while the handle is live. All calls stay on
;; the single Racket OS thread (the STA the environment was created on).
;;
;; FFI findings (verified, reusable):
;;   - COM vtable methods are read with _fpointer and called via
;;     (cast fn _fpointer (_fun ...)). Using _pointer instead returns garbage.
;;   - out parameters ([out] T**) use the two-arrow form:
;;       (_fun _pointer (p : (_ptr o _pointer)) -> (r : _int32) -> (values r p))
;;   - ALWAYS check the HRESULT before using the out value.
;;   - The async init chain must run inside the callbacks (each callback
;;     advances the next step); our PeekMessage pump on the same thread
;;     delivers them.
;;
;; Requires the WebView2Loader.dll matching the process architecture, shipped
;; under glaze/native/win-x64/ or win-arm64/. The WebView2 Evergreen Runtime
;; is preinstalled on Windows 11.

(require ffi/unsafe
         ffi/unsafe/atomic
         ffi/unsafe/custodian
         racket/async-channel
         racket/list
         racket/path
         racket/string
         racket/system
         racket/runtime-path
         "../native-transport.rkt"
         "../tray/tray-protocol.rkt"
         "../private/com-lifetime.rkt"
         "../private/com-apartment.rkt"
         "../private/close-completion.rkt"
         "../private/win-stdio.rkt"
         "../private/win32-arch.rkt"
         "../private/windows-capture.rkt")

(provide open-webview
         supported?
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
         win:webview?
         win:webview-hwnd
         win:live-event-handler-count
         win:live-completion-handler-count
         win:live-options-count
         win:apartment-activity-count)

(define-runtime-path here ".")
(define loader-path (build-path here ".." "native" (webview2-loader-subdir) "WebView2Loader"))

(define user32 (ffi-lib "user32"))
(define kernel32 (ffi-lib "kernel32"))
(define ole32 (ffi-lib "ole32"))

;; Opt in to a dark non-client area. Attribute 20 is a request, not a
;; "follow the system" switch: 1 forces a dark caption on every build that
;; supports it, so 'system resolves the AppsUseLightTheme preference
;; explicitly (see system-apps-dark?). Older systems may reject the
;; attribute; leave their default frame intact.
(define dwmapi
  (with-handlers ([exn:fail? (lambda (_) #f)])
    (ffi-lib "dwmapi")))
(define DwmSetWindowAttribute
  (and dwmapi
       (get-ffi-obj "DwmSetWindowAttribute"
                    dwmapi
                    (_fun _pointer _uint32 _pointer _uint32 -> _int32)
                    (lambda () #f))))
(define DWMWA_USE_IMMERSIVE_DARK_MODE 20)
(define DWMWA_CAPTION_COLOR 35)
(define DWMWA_TEXT_COLOR 36)
(define DWMWA_COLOR_DEFAULT #xFFFFFFFF)

;; HIGHCONTRASTW uses native pointer alignment on both Windows architectures.
(define-cstruct _HIGHCONTRASTW ([size _uint32] [flags _uint32] [scheme _pointer]))
(define SystemParametersInfoW
  (get-ffi-obj "SystemParametersInfoW"
               user32
               (_fun _uint32 _uint32 _pointer _uint32 -> _int32)
               (lambda () #f)))

(define (high-contrast-or-unknown?)
  (or (not SystemParametersInfoW)
      (let ([hc (make-HIGHCONTRASTW (ctype-sizeof _HIGHCONTRASTW) 0 #f)])
        (or (zero? (SystemParametersInfoW #x0042 (ctype-sizeof _HIGHCONTRASTW) hc 0))
            (not (zero? (bitwise-and (HIGHCONTRASTW-flags hc) 1)))))))

;; The "apps use light theme" preference is the only documented source for
;; the system app appearance. DWMWA_USE_IMMERSIVE_DARK_MODE does not follow
;; the system: 1 always forces a dark caption, so 'system must resolve the
;; preference here and again on every WM_SETTINGCHANGE.
(define advapi32
  (with-handlers ([exn:fail? (lambda (_) #f)])
    (ffi-lib "Advapi32")))
(define RegGetValueW
  (and advapi32
       (with-handlers ([exn:fail? (lambda (_) #f)])
         (get-ffi-obj "RegGetValueW"
                      advapi32
                      (_fun _int64
                            _string/utf-16
                            _string/utf-16
                            _uint32
                            _pointer
                            (data : (_ptr o _uint32))
                            (size : (_ptr o _uint32))
                            ->
                            (r : _int32)
                            ->
                            (values r data))
                      (lambda () #f)))))
(define HKEY_CURRENT_USER #x-7FFFFFFF)
(define RRF_RT_REG_DWORD #x00000010)

;; #t when the user picked the dark app theme; an unreadable preference falls
;; back to light, which is the Windows default.
(define (system-apps-dark?)
  (and RegGetValueW
       (let-values ([(r data) (RegGetValueW
                               HKEY_CURRENT_USER
                               "Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize"
                               "AppsUseLightTheme"
                               RRF_RT_REG_DWORD
                               #f)])
         (and (zero? r) (zero? data)))))

(define (dwm-set-value! hwnd attribute value)
  (and hwnd
       DwmSetWindowAttribute
       (let ([p (malloc _uint32 'atomic)])
         (ptr-set! p _uint32 value)
         (zero? (DwmSetWindowAttribute hwnd attribute p (ctype-sizeof _uint32))))))

(define (reset-caption-colors! hwnd)
  (dwm-set-value! hwnd DWMWA_CAPTION_COLOR DWMWA_COLOR_DEFAULT)
  (dwm-set-value! hwnd DWMWA_TEXT_COLOR DWMWA_COLOR_DEFAULT)
  (void))

(define (apply-titlebar-theme! hwnd mode)
  (cond
    [(eq? mode 'system)
     (reset-caption-colors! hwnd)
     ;; System mode must also defer to accessibility contrast settings.
     ;; Keep the default request usable when the contrast probe is absent.
     (dwm-set-value! hwnd
                     DWMWA_USE_IMMERSIVE_DARK_MODE
                     (if (and (not (high-contrast-or-unknown?)) (system-apps-dark?)) 1 0))
     #t]
    [(high-contrast-or-unknown?)
     ;; Explicit colors must never override accessibility contrast settings.
     (reset-caption-colors! hwnd)
     (dwm-set-value! hwnd DWMWA_USE_IMMERSIVE_DARK_MODE 0)
     #f]
    [(eq? mode 'light)
     (reset-caption-colors! hwnd)
     (dwm-set-value! hwnd DWMWA_USE_IMMERSIVE_DARK_MODE 0)]
    [(eq? mode 'dark)
     (define caption? (dwm-set-value! hwnd DWMWA_CAPTION_COLOR #x202020))
     (define text? (and caption? (dwm-set-value! hwnd DWMWA_TEXT_COLOR #xFFFFFF)))
     (cond
       [text? #t]
       [else
        (reset-caption-colors! hwnd)
        #f])]
    [else #f]))
(define loader
  (or (with-handlers ([exn:fail? (lambda (e) #f)])
        (ffi-lib loader-path))
      ;; Packaged apps: raco distribute extracts runtime-path files into a
      ;; flat exts tree, so loader-path's ".." hop out of it never exists
      ;; there. Fall back to the bare loader name, which LoadLibrary resolves
      ;; against the executable's directory — build-app stages the DLL there.
      (with-handlers ([exn:fail? (lambda (e) #f)])
        (ffi-lib "WebView2Loader"))))

(define S_OK 0)
;; HRESULT is signed: the unsigned literal does not fit the _int32
;; callback return type (QI for an unsupported IID would crash).
(define E_NOINTERFACE (- #x80004002 #x100000000))
;; Teardown abort: the runtime delivers this through the controller callback
;; when in-flight controller work is aborted by parent-window destruction.
(define E_ABORT (- #x80004004 #x100000000))
(define IID-IUnknown (bytes 0 0 0 0 0 0 0 0 #xC0 0 0 0 0 0 0 #x46))
;; Official SDK 1.0.2903.40, x64 and ARM64 ABI probe run 47593938424.
(define IID-CoreWebView2-13
  (bytes #xA8 #x09 #x5F #xF7 #x7E #x66 #x83 #x49 #x88 #xD6 #xC8 #x77 #x3F #x31 #x5E #x84))
;; ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler
(define IID-EnvHandler
  (bytes #x89 #x33 #x8A #x4E #xC9 #xD8 #x42 #x32 #x9C #x0E #x9C #xCB #x5B #x9F #x79 #xF5))
;; ICoreWebView2CreateCoreWebView2ControllerCompletedHandler
(define IID-CtrlHandler
  (bytes #xE0 #xA7 #xC1 #x63 #x68 #xCB #x3B #x44 #x8B #xA8 #x4D #x08 #xCF #x11 #xF0 #xAE))
;; ICoreWebView2EnvironmentOptions (WebView2.h 1.0.2903.40:
;; IID = 2fde08a8-1e9a-4766-8c05-95a9ceb9d1c5)
(define IID-EnvOptions
  (bytes #xA8 #x08 #xDE #x2F #x9A #x1E #x66 #x47 #x8C #x05 #x95 #xA9 #xCE #xB9 #xD1 #xC5))
;; ICoreWebView2WebMessageReceivedEventHandler
(define IID-WebMessageHandler
  (bytes #x19 #x3F #x21 #x57 #xE6 #x00 #xFA #x49 #x8E #x07 #x89 #x8E #xA0 #x1E #xCB #xD2))
;; ICoreWebView2WebResourceRequestedEventHandler
(define IID-WebResourceHandler
  (bytes #x4C #xB7 #x00 #xAB #xF1 #x15 #x46 #x46 #x80 #xE8 #xE7 #x63 #x41 #xD2 #x5D #x71))

;; Error-path diagnostics: unconditional, rare, and the only thing a terminal
;; run or a log sink sees by default.
(define (log fmt . args)
  (apply fprintf (current-error-port) (string-append "[glaze-win-webview] " fmt "\n") args))

;; Hot-path chatter (one line per resource request and per bridge message).
;; Opt-in with GLAZE_DEBUG=1 (the switch is defined in private/win-stdio):
;; printed unconditionally it was the first stdio write of every packaged
;; app, which on Windows made the Racket runtime open a console window and
;; then flood it (glaze#173).
(define (trace fmt . args)
  (when debug-trace-enabled?
    (apply fprintf (current-error-port) (string-append "[glaze-win-webview] " fmt "\n") args)))

;; UTF-16 helper (Racket has no string->bytes/utf-16).
(define conv (bytes-open-converter "platform-UTF-8" "platform-UTF-16"))
(define (wstr s)
  (define-values (out _in _status) (bytes-convert conv (string->bytes/utf-8 s)))
  (define n (bytes-length out))
  (define p (malloc _uint8 (+ n 2) 'raw))
  (memcpy p out n)
  (ptr-set! p _uint16 (quotient n 2) 0)
  p)

;; Temporary borrowed UTF-16 input for synchronous native calls.
;; Keep raw allocation ownership distinct from COM-owned return strings.
(define (call-with-wstr s proc)
  (define p (wstr s))
  (dynamic-wind void (lambda () (proc p)) (lambda () (free p))))

;; NOTE: bytes-open-converter is one-directional; converting UTF-16 back
;; with a UTF-8->UTF-16 converter silently produces garbage ("E\0\0\0...").
;; Walk the UTF-16 units directly instead.
(define (wstr->string p)
  (and p
       (let loop ([i 0]
                  [chars '()])
         (define u (ptr-ref p _uint16 i))
         (cond
           [(zero? u) (list->string (reverse chars))]
           [(<= #xD800 u #xDBFF)
            (define low (ptr-ref p _uint16 (add1 i)))
            (if (<= #xDC00 low #xDFFF)
                (loop (+ i 2)
                      (cons (integer->char (+ #x10000 (* (- u #xD800) #x400) (- low #xDC00))) chars))
                (loop (add1 i) (cons #\uFFFD chars)))]
           [(<= #xDC00 u #xDFFF) (loop (add1 i) (cons #\uFFFD chars))]
           [else (loop (add1 i) (cons (integer->char u) chars))]))))

(define (ptr->bytes p n)
  (define bs (make-bytes n))
  (memcpy bs p n)
  bs)

;; Read vtable[index] as a callable function pointer.
(define (vtfn obj index)
  (define vtable (ptr-ref obj _pointer))
  (ptr-ref (ptr-add vtable (* index (ctype-sizeof _pointer))) _fpointer))

;; ---- COM handler objects (hand-built vtable; function pointers kept alive) ----
;; Event and completion handlers use shared process-lifetime vtables. Only the
;; per-object state and one pointer-sized native allocation are retired.
;; Unlike the old per-object function pointers, the executing trampoline
;; cannot disappear when Release reaches zero.
(struct shared-handler-state (kind iid invoke ref))
(define shared-handlers (make-hash))
;; Backend-only diagnostic for the native E2E lifecycle gate.
(define (live-handler-count kind)
  (for/sum ([state (in-hash-values shared-handlers)] #:when
                                                     (eq? kind (shared-handler-state-kind state)))
           1))
(define (win:live-event-handler-count)
  (live-handler-count 'event))
(define (win:live-completion-handler-count)
  (live-handler-count 'completion))
(define (win:live-options-count)
  (live-handler-count 'options))
(define shared-retirements (make-com-retirement-queue))
(define (shared-handler-key obj)
  (cast obj _pointer _uintptr))
(define (shared-handler-state-of obj)
  (hash-ref shared-handlers (shared-handler-key obj)))
(define (shared-qi self in-iid out)
  (define state (shared-handler-state-of self))
  (define incoming (ptr->bytes in-iid 16))
  (cond
    [(or (bytes=? incoming (shared-handler-state-iid state)) (bytes=? incoming IID-IUnknown))
     (com-ref-retain! (shared-handler-state-ref state))
     (ptr-set! out _pointer 0 self)
     S_OK]
    [else
     (ptr-set! out _pointer 0 #f)
     E_NOINTERFACE]))
(define (shared-addref self)
  (com-ref-retain! (shared-handler-state-ref (shared-handler-state-of self))))
(define (shared-release self)
  (define count (com-ref-release! (shared-handler-state-ref (shared-handler-state-of self))))
  ;; The shared vtable and its callbacks are permanently rooted. No code
  ;; accesses self after retiring its data, so freeing just that allocation
  ;; here is equivalent to a native COM object's final Release/delete this.
  (com-retirement-drain! shared-retirements)
  count)
(define (shared-invoke self arg1 arg2)
  (define state (shared-handler-state-of self))
  (dynamic-wind void
                (lambda ()
                  (with-handlers ([exn:fail? (lambda (e)
                                               (log "COM callback failed: ~a" (exn-message e))
                                               (- #x80004005 #x100000000))])
                    (call-with-com-ref (shared-handler-state-ref state)
                                       (lambda ()
                                         ((shared-handler-state-invoke state) arg1 arg2)
                                         S_OK))))
                (lambda () (com-retirement-drain! shared-retirements))))
;; Invoke(self, sender, args) has two pointer arguments, unlike the
;; initialization callbacks' (self, HRESULT, result) signature.
(define shared-fn-qi (function-ptr shared-qi (_fun _pointer _pointer _pointer -> _int32)))
(define shared-fn-add (function-ptr shared-addref (_fun _pointer -> _uint32)))
(define shared-fn-rel (function-ptr shared-release (_fun _pointer -> _uint32)))
(define event-fn-inv (function-ptr shared-invoke (_fun _pointer _pointer _pointer -> _int32)))
(define completion-fn-inv (function-ptr shared-invoke (_fun _pointer _int32 _pointer -> _int32)))
(define (make-handler-vtable invoke-fn)
  (define vt (malloc (* 4 (ctype-sizeof _pointer)) _pointer 'raw))
  (for ([fn (in-list (list shared-fn-qi shared-fn-add shared-fn-rel invoke-fn))]
        [i (in-naturals)])
    (ptr-set! vt _pointer i fn))
  vt)
(define event-vtable (make-handler-vtable event-fn-inv))
(define completion-vtable (make-handler-vtable completion-fn-inv))

(define (make-shared-handler kind iid invoke vtable)
  (define obj (malloc (ctype-sizeof _pointer) _pointer 'raw))
  (define key (shared-handler-key obj))
  ;; Hold through the final COM Release, including a callback that arrives
  ;; after its originating window has timed out or closed.
  (define activity (com-apartment-hold! webview-apartment kind))
  (define ref
    (make-com-ref shared-retirements
                  (lambda ()
                    (hash-remove! shared-handlers key)
                    (free obj)
                    (com-apartment-release! webview-apartment activity))))
  (ptr-set! obj _pointer 0 vtable)
  (hash-set! shared-handlers key (shared-handler-state kind iid invoke ref))
  obj)

(define (make-com-event-handler iid on-event)
  (make-shared-handler 'event iid on-event event-vtable))
(define (make-com-handler iid on-invoke)
  (make-shared-handler 'completion iid on-invoke completion-vtable))

;; A COM method receives a borrowed [in] pointer; if it stores that
;; pointer for asynchronous use, it must AddRef its own reference.
;; Never leave the initial reference alive until completion, since a
;; rejected request may never call Invoke.
(define (call-with-owned-handler handler proc)
  (dynamic-wind void
                (lambda () (proc handler))
                (lambda ()
                  (when handler
                    (shared-release handler)))))

;; Registration borrows the caller's reference; WebView2 retains its own
;; on success and releases it on Controller.Close. Always release the
;; initial owner, including failed registration.
(define (register-com-event! cwv idx handler)
  (dynamic-wind
   void
   (lambda ()
     (define add
       (cast
        (vtfn cwv idx)
        _fpointer
        (_fun _pointer _pointer (token : (_ptr o _int64)) -> (hr : _int32) -> (values hr token))))
     (define-values (hr _token) (add cwv handler))
     (when (negative? hr)
       (error 'open-webview
              "event registration slot ~a failed: 0x~x"
              idx
              (bitwise-and hr #xffffffff))))
   (lambda () (shared-release handler))))

;; ---- Environment options object (hand-built COM, glaze#143) ----
;; The bundled WebView2Loader.dll does not export
;; CreateCoreWebView2EnvironmentOptions, so the options interface is
;; implemented here with the same hand-built-vtable technique as the
;; handlers above. Vtable order verified against WebView2.h 1.0.2903.40:
;;   IUnknown 0..2, get/put_AdditionalBrowserArguments 3/4,
;;   get/put_Language 5/6, get/put_TargetCompatibleBrowserVersion 7/8,
;;   get/put_AllowSingleSignOnUsingOSPrimaryAccount 9/10.
;; Propget strings are COM-owned: the caller frees them with
;; CoTaskMemFree, so they must come from CoTaskMemAlloc (ole32, bound above).
(define CoTaskMemAlloc (get-ffi-obj "CoTaskMemAlloc" ole32 (_fun _size -> _pointer)))
(define CoTaskMemFree (get-ffi-obj "CoTaskMemFree" ole32 (_fun _pointer -> _void)))

;; Only for caller-owned strings returned through COM out parameters.
;; Incoming callback arguments remain borrowed and must not be freed.
(define (take-com-wstr p)
  (and p (dynamic-wind void (lambda () (wstr->string p)) (lambda () (CoTaskMemFree p)))))
(define (com-wstr s)
  ;; CoTaskMemAlloc'd null-terminated UTF-16 copy of s.
  (define-values (out _in _status) (bytes-convert conv (string->bytes/utf-8 s)))
  (define n (bytes-length out))
  (define p (CoTaskMemAlloc (+ n 2)))
  (unless p
    (error 'com-wstr "CoTaskMemAlloc failed"))
  (memcpy p out n)
  (ptr-set! p _uint16 (quotient n 2) 0)
  p)
;; The options object uses the same IUnknown operations as the handlers.
;; Its per-instance payload is a box of browser arguments, not an Invoke
;; procedure. All property trampolines and the vtable remain rooted.
(define (options-args-box self)
  (shared-handler-state-invoke (shared-handler-state-of self)))
(define (options-get-args self out)
  (ptr-set! out _pointer 0 #f)
  (with-handlers ([exn:fail? (lambda (e)
                               (log "options getter failed: ~a" (exn-message e))
                               (- #x80004005 #x100000000))])
    (ptr-set! out _pointer 0 (com-wstr (unbox (options-args-box self))))
    S_OK))
(define (options-put-args self value)
  (with-handlers ([exn:fail? (lambda (e)
                               (log "options setter failed: ~a" (exn-message e))
                               (- #x80004005 #x100000000))])
    (set-box! (options-args-box self)
              (if value
                  (wstr->string value)
                  ""))
    S_OK))
(define (options-get-null self out)
  ;; Language: null means "use the browser default".
  (ptr-set! out _pointer 0 #f)
  S_OK)
(define (options-get-ver self out)
  ;; TargetCompatibleBrowserVersion must name an installed runtime:
  ;; null/empty fails environment validation with E_INVALIDARG and an
  ;; uninstalled version with E_FILENOTFOUND (empirical, WebView2
  ;; runtime 157). Report the available evergreen runtime version.
  (define-values (hr vp)
    (if GetAvailableCoreWebView2BrowserVersionString
        (GetAvailableCoreWebView2BrowserVersionString #f)
        (values -1 #f)))
  (cond
    [(and (zero? hr) vp)
     ;; Both APIs use caller-owned CoTaskMemFree strings. Transfer the
     ;; original allocation to the options getter's caller rather than
     ;; decoding, copying and leaking the loader's allocation.
     (ptr-set! out _pointer 0 vp)
     S_OK]
    [else
     (ptr-set! out _pointer 0 #f)
     (when vp
       (CoTaskMemFree vp))
     (if (negative? hr)
         hr
         (- #x80004005 #x100000000))]))
(define (options-put-ignore self value)
  S_OK)
(define (options-get-false self out)
  (ptr-set! out _int32 0 0)
  S_OK)
(define options-fn-ga (function-ptr options-get-args (_fun _pointer _pointer -> _int32)))
(define options-fn-pa (function-ptr options-put-args (_fun _pointer _pointer -> _int32)))
(define options-fn-gn (function-ptr options-get-null (_fun _pointer _pointer -> _int32)))
(define options-fn-gv (function-ptr options-get-ver (_fun _pointer _pointer -> _int32)))
(define options-fn-pi (function-ptr options-put-ignore (_fun _pointer _pointer -> _int32)))
(define options-fn-gf (function-ptr options-get-false (_fun _pointer _pointer -> _int32)))
(define options-fn-pb (function-ptr options-put-ignore (_fun _pointer _int32 -> _int32)))
(define options-vtable (malloc (* 11 (ctype-sizeof _pointer)) _pointer 'raw))
(for ([fn (in-list (list shared-fn-qi
                         shared-fn-add
                         shared-fn-rel
                         options-fn-ga
                         options-fn-pa
                         options-fn-gn
                         options-fn-pi
                         options-fn-gv
                         options-fn-pi
                         options-fn-gf
                         options-fn-pb))]
      [i (in-naturals)])
  (ptr-set! options-vtable _pointer i fn))

(define (make-environment-options browser-args)
  (make-shared-handler 'options IID-EnvOptions (box browser-args) options-vtable))
;; Acceptance-only escape hatch (glaze#143): synthetic-click media playback
;; for real-window acceptance harnesses. Default off; shipped apps must
;; never set it (it weakens the autoplay gesture gate process-wide).
(define (allow-programmatic-playback?)
  (equal? (getenv "GLAZE_ALLOW_PROGRAMMATIC_PLAYBACK") "1"))

;; Memory IStream for CreateWebResourceResponse (shcore, Windows 8+).
(define shcore
  (with-handlers ([exn:fail? (lambda (e) #f)])
    (ffi-lib "shcore")))
(define SHCreateMemStream
  (and shcore
       (get-ffi-obj "SHCreateMemStream" shcore (_fun _pointer _uint -> _pointer) (lambda () #f))))

;; ---- Win32 / WebView2 bindings ----
(define CreateCoreWebView2EnvironmentWithOptions
  (and loader
       (get-ffi-obj "CreateCoreWebView2EnvironmentWithOptions"
                    loader
                    (_fun _pointer _pointer _pointer _pointer -> _int32)
                    (lambda () #f))))
(define GetAvailableCoreWebView2BrowserVersionString
  (and loader
       (get-ffi-obj "GetAvailableCoreWebView2BrowserVersionString"
                    loader
                    (_fun _pointer (p : (_ptr o _pointer)) -> (r : _int32) -> (values r p))
                    (lambda () #f))))
(define RegisterClassExW
  (get-ffi-obj "RegisterClassExW" user32 (_fun _pointer -> _ushort) (lambda () #f)))
;; Window icon. `raco exe --ico` stores the application icon as the module's
;; icon group named "APPLICATION" (the name GRacket.exe's own icon has). A
;; window class registered without icons gets the generic blank icon in the
;; title bar and Alt-Tab even though the executable carries the right one.
(define LoadImageW
  (get-ffi-obj "LoadImageW"
               user32
               (_fun _pointer _pointer _uint _int _int _uint -> _pointer)
               (lambda () #f)))
(define IMAGE_ICON 1)
(define LR_DEFAULTSIZE #x40)
(define LR_SHARED #x8000)
(define SM_CXSMICON 49)
(define SM_CYSMICON 50)
(define app-icon-group (wstr "APPLICATION"))

;; Loads an icon from the executable's resources: the "APPLICATION" group
;; first, then the first integer-identified group. #f when neither exists or
;; the FFI entry is unavailable; the caller then registers a class without an
;; icon, which is the pre-fix behavior.
(define (load-app-icon module cx cy flags)
  (and LoadImageW
       module
       (or (LoadImageW module app-icon-group IMAGE_ICON cx cy flags)
           (LoadImageW module (cast 1 _intptr _pointer) IMAGE_ICON cx cy flags))))
(define CreateWindowExW
  (get-ffi-obj "CreateWindowExW"
               user32
               (_fun _uint
                     _pointer
                     _pointer
                     _uint
                     _int
                     _int
                     _int
                     _int
                     _intptr
                     _pointer
                     _pointer
                     _pointer
                     ->
                     _pointer)
               (lambda () #f)))
(define DefWindowProcW
  (get-ffi-obj "DefWindowProcW"
               user32
               (_fun _pointer _uint _uintptr _intptr -> _intptr)
               (lambda () #f)))
(define ShowWindow (get-ffi-obj "ShowWindow" user32 (_fun _pointer _int -> _bool) (lambda () #f)))
(define PeekMessageW
  (get-ffi-obj "PeekMessageW"
               user32
               (_fun _pointer _pointer _uint _uint _uint -> _bool)
               (lambda () #f)))
(define TranslateMessage
  (get-ffi-obj "TranslateMessage" user32 (_fun _pointer -> _bool) (lambda () #f)))
(define DispatchMessageW
  (get-ffi-obj "DispatchMessageW" user32 (_fun _pointer -> _intptr) (lambda () #f)))
(define PostMessageW
  (get-ffi-obj "PostMessageW" user32 (_fun _pointer _uint _uintptr _intptr -> _bool) (lambda () #f)))
(define GetModuleHandleW
  (get-ffi-obj "GetModuleHandleW" kernel32 (_fun _pointer -> _pointer) (lambda () #f)))
(define CoInitialize (get-ffi-obj "CoInitialize" ole32 (_fun _pointer -> _int32) (lambda () #f)))
(define GetCurrentThreadId (get-ffi-obj "GetCurrentThreadId" kernel32 (_fun -> _uint32)))
(define webview-apartment (make-com-apartment))
(define (win:apartment-activity-count)
  (com-apartment-activity-count webview-apartment))
(define (ensure-webview-apartment!)
  (unless CoInitialize
    (error 'open-webview "CoInitialize unavailable"))
  ;; The backend runs in one Racket place on a single native STA. Keep
  ;; one initialization reference for its lifetime, not one per window.
  ;; Do not uninitialize on last-window close: pending asynchronous
  ;; creation callbacks can still hold references and need this apartment.
  (call-as-atomic
   (lambda ()
     (com-apartment-ensure! webview-apartment GetCurrentThreadId (lambda () (CoInitialize #f))))))
(define GetClientRect
  (get-ffi-obj "GetClientRect" user32 (_fun _pointer _pointer -> _bool) (lambda () #f)))

(define-cstruct _WNDCLASSEXW
                ([cbSize _uint] [style _uint]
                                [lpfnWndProc _pointer]
                                [cbClsExtra _int]
                                [cbWndExtra _int]
                                [hInstance _pointer]
                                [hIcon _pointer]
                                [hCursor _pointer]
                                [hbrBackground _pointer]
                                [lpszMenuName _pointer]
                                [lpszClassName _pointer]
                                [hIconSm _pointer]))
(define-cstruct _MSG
                ([hwnd _pointer] [message _uint]
                                 [wParam _uintptr]
                                 [lParam _intptr]
                                 [time _uint]
                                 [pt _int]
                                 [pt2 _int]))
(define-cstruct _POINT ([x _long] [y _long]))
(define-cstruct _RECT ([left _long] [top _long] [right _long] [bottom _long]))
(define-cstruct _WINDOWPLACEMENT
                ([length _uint] [flags _uint]
                                [showCmd _uint]
                                [ptMinPosition _POINT]
                                [ptMaxPosition _POINT]
                                [rcNormalPosition _RECT]
                                [rcDevice _RECT]))
(define WM_DESTROY 2)
(define WM_CLOSE 16)
(define WM_SIZE 5)
(define WM_SETTINGCHANGE #x001A)
(define WM_THEMECHANGED #x031A)
(define WM_QUIT 18)
(define WM_COMMAND 273)
(define WS_OVERLAPPEDWINDOW #x00CF0000)
(define CW_USEDEFAULT -2147483648)
(define SW_SHOW 5)
(define PM_REMOVE 1)

;; After a failed open there may be no live window pump. Keep one
;; backend-owned late-completion pump while a native creation handler is
;; still retained. This is not a shutdown trigger: a runtime that never
;; releases its handler keeps the apartment conservatively owned.
;; This custodian is intentionally rooted at the Racket place rather than
;; the application or transport worker that initiated a failed open.
;; It owns only the late-completion pump, not application windows or
;; bridge workers. The pump retires itself when creation handlers reach
;; zero. A never-completing native request retains conservative ownership
;; until the place ends.
(define late-completion-custodian (make-custodian-at-root))
(define late-completion-pump #f)
(define (start-late-completion-thread proc)
  (parameterize ([current-custodian late-completion-custodian])
    (thread proc)))
(define (ensure-late-completion-pump!)
  (call-as-atomic
   (lambda ()
     (when (and (positive? (win:live-completion-handler-count))
                (or (not late-completion-pump) (thread-dead? late-completion-pump)))
       (set! late-completion-pump
             (start-late-completion-thread
              (lambda ()
                (define msg (malloc (ctype-sizeof _MSG) 'atomic))
                (dynamic-wind
                 void
                 (lambda ()
                   (let loop ()
                     ;; Publish the stopped state atomically with the zero
                     ;; check so a new failure cannot miss the handoff.
                     (define pending?
                       (call-as-atomic (lambda ()
                                         (cond
                                           [(positive? (win:live-completion-handler-count)) #t]
                                           [else
                                            (set! late-completion-pump #f)
                                            #f]))))
                     (when pending?
                       (unless (equal? (GetCurrentThreadId) (com-apartment-owner webview-apartment))
                         (error 'webview2 "late completion pump left its native STA"))
                       (when (PeekMessageW msg #f 0 0 PM_REMOVE)
                         (TranslateMessage msg)
                         (DispatchMessageW msg))
                       (sleep 0.02)
                       (loop))))
                 (lambda ()
                   (call-as-atomic (lambda ()
                                     (when (eq? late-completion-pump (current-thread))
                                       (set! late-completion-pump #f)))))))))))))

;; Private fault-injection support. Only the test submodule exposes this
;; parameter; production callers retain the normal asynchronous startup.
(define abort-startup-after-request (make-parameter #f))
(define late-environment-callbacks 0)
(define late-controller-callbacks 0)
(module+ test-support
  (provide abort-startup-after-request
           late-startup-callback-counts)
  (define (late-startup-callback-counts)
    (list late-environment-callbacks late-controller-callbacks)))

;; RegisterClassExW/CreateWindowExW read this as UTF-16; a byte string would
;; register the ASCII bytes as UTF-16 code units (a mojibake name that
;; FindWindow and every inspection tool cannot match).
(define class-name (wstr "GlazeWebView"))

;; The HWND of the host window: #f until init creates it and after close.
;; Backend surface (Windows only), for checks that inspect the native window.
(define (win:webview-hwnd wv)
  (unbox (win:webview-hwnd-box wv)))

(struct win:webview
        (hwnd-box [controller-box #:mutable]
                  [cwv-box #:mutable]
                  [environment #:mutable]
                  [url #:mutable]
                  ready?-box
                  error-box
                  closed?-box
                  close-requested?-box
                  [close-owner #:mutable]
                  native-close-done
                  [thread #:mutable]
                  [deliver-queue #:mutable]
                  before-close
                  on-close
                  [appearance #:mutable]
                  isolated-profile?
                  theme-dirty?-box
                  [activity #:mutable]
                  [menu-state #:mutable])
  #:transparent)

;; WebView2 locks its user-data folder and keeps the lock briefly after
;; close. A fixed path, or even one folder per process, made a second window
;; in the same test (or a concurrent process) abort CreateController with
;; E_ABORT. Each open gets its own folder; GLAZE_WEBVIEW2_DATA_DIR still
;; selects a stable path for products that want a shared cache.
(define webview2-data-counter (box 0))
(define (new-webview2-data-folder configured)
  (or (and configured (string->path configured))
      (let ()
        (set-box! webview2-data-counter (add1 (unbox webview2-data-counter)))
        (build-path (find-system-path 'temp-dir)
                    (format "glaze-webview2-~a-~a-~a"
                            (current-seconds)
                            (unbox webview2-data-counter)
                            (random 1000000))))))

(define (supported?)
  (and (eq? (system-type 'os) 'windows) loader CreateCoreWebView2EnvironmentWithOptions #t))

;; WM_CLOSE from the title bar: forward to our close semantics.
(define wndprocs (make-hasheq)) ; hwnd-addr -> wv (for WM_CLOSE dispatch)
(define (resize-controller! wv hwnd)
  ;; Keep the WebView glued to the client area on window resizes.
  (define controller (win:webview-controller-box wv))
  (when controller
    (define rc (make-RECT 0 0 0 0))
    (GetClientRect hwnd rc)
    (define put-bounds (cast (vtfn controller 6) _fpointer (_fun _pointer _RECT -> _int32)))
    (put-bounds controller (make-RECT 0 0 (RECT-right rc) (RECT-bottom rc)))))

(define wndproc-cptr
  (function-ptr
   (lambda (hwnd msg w l)
     (cond
       [(= msg WM_SIZE)
        (define wv (hash-ref wndprocs (cast hwnd _pointer _uintptr) #f))
        (when wv
          (resize-controller! wv hwnd))
        0]
       [(or (= msg WM_SETTINGCHANGE) (= msg WM_THEMECHANGED))
        (define wv (hash-ref wndprocs (cast hwnd _pointer _uintptr) #f))
        (when wv
          (apply-titlebar-theme! hwnd (win:webview-appearance wv))
          ;; Defer COM calls outside the native window callback.
          (set-box! (win:webview-theme-dirty?-box wv) #t))
        (DefWindowProcW hwnd msg w l)]
       [(= msg WM_COMMAND)
        ;; Menu bar selection: LOWORD(wParam) is the menu id.
        (define id (bitwise-and w #xFFFF))
        (define wv (hash-ref wndprocs (cast hwnd _pointer _uintptr) #f))
        (define state (and wv (win:webview-menu-state wv)))
        (define thunk
          (and state
               (not (unbox (win:webview-closed?-box wv)))
               (zero? l)
               (zero? (bitwise-and w #xFFFF0000))
               (hash-ref (window-menu-actions state) id #f)))
        (when thunk
          (with-handlers ([exn:fail? (lambda (e) ((current-glaze-error-reporter) e "webview:menu"))])
            (thunk)))
        0]
       [(= msg WM_CLOSE)
        (define wv (hash-ref wndprocs (cast hwnd _pointer _uintptr) #f))
        (cond
          [wv
           ;; WndProc is an atomic FFI callback. Do not run on-close,
           ;; sleep, or pump nested messages on this stack.
           (unless (unbox (win:webview-closed?-box wv))
             (set-box! (win:webview-close-requested?-box wv) #t))
           0]
          [else (DefWindowProcW hwnd msg w l)])]
       [(= msg WM_DESTROY)
        (define key (cast hwnd _pointer _uintptr))
        (define wv (hash-ref wndprocs key #f))
        (when wv
          ;; DestroyWindow owns destruction of the installed menu handle.
          (set-win:webview-menu-state! wv #f)
          (set-box! (win:webview-hwnd-box wv) #f))
        (hash-remove! wndprocs key)
        0]
       [else (DefWindowProcW hwnd msg w l)]))
   (_fun _pointer _uint _uintptr _intptr -> _intptr)))

;; WM_CLOSE path needs DestroyWindow.
(define DestroyWindow (get-ffi-obj "DestroyWindow" user32 (_fun _pointer -> _bool) (lambda () #f)))
(define (DestroyWindow-maybe hwnd)
  (when DestroyWindow
    (DestroyWindow hwnd))
  0)

;; Controller teardown shared by `close` and the WM_CLOSE path (glaze#146):
;; Close the controller BEFORE destroying its parent HWND, then pump briefly
;; so teardown callbacks land while the window is marked closed. Destroying
;; the window first aborts in-flight controller work and the runtime delivers
;; E_ABORT through the creation callback mid-teardown (hosted-runner flake).
;; ICoreWebView2Controller::Close = vtable slot 24 (WebView2.h 1.0.2903.40:
;; IUnknown 0..2, IsVisible 3/4, Bounds 5/6, ZoomFactor 7/8, ZoomChanged 9/10,
;; SetBoundsAndZoomFactor 11, MoveFocus 12, MoveFocusRequested 13/14,
;; GotFocus 15/16, LostFocus 17/18, AcceleratorKeyPressed 19/20,
;; ParentWindow 21/22, NotifyParentWindowPositionChanged 23, Close 24).
(define (teardown-controller! wv)
  (define controller (win:webview-controller-box wv))
  (define cwv (win:webview-cwv-box wv))
  (define env (win:webview-environment wv))
  ;; Detach before Close, which can re-enter the message pump. Event
  ;; callbacks check closed? before touching their borrowed wiring.
  (set-win:webview-controller-box! wv #f)
  (set-win:webview-cwv-box! wv #f)
  (set-win:webview-environment! wv #f)
  (dynamic-wind
   void
   (lambda ()
     (when controller
       (define close-ctrl (cast (vtfn controller 24) _fpointer (_fun _pointer -> _int32)))
       (close-ctrl controller)
       (define msg (malloc (ctype-sizeof _MSG) 'atomic))
       (let loop ([deadline (+ (current-inexact-milliseconds) 200)])
         (when (PeekMessageW msg #f 0 0 PM_REMOVE)
           (TranslateMessage msg)
           (DispatchMessageW msg))
         (when (< (current-inexact-milliseconds) deadline)
           (sleep 0.01)
           (loop deadline)))))
   (lambda ()
     ;; Each interface owns exactly one reference, independently of the
     ;; others. Release in dependency order even if teardown raises.
     (dynamic-wind
      void
      (lambda () (release-com! cwv))
      (lambda ()
        (dynamic-wind void (lambda () (release-com! controller)) (lambda () (release-com! env))))))))

;; COM out-param call helpers: always surface the HRESULT.
(define (call-with-out obj idx)
  (define fn
    (cast (vtfn obj idx)
          _fpointer
          (_fun _pointer (p : (_ptr o _pointer)) -> (r : _int32) -> (values r p))))
  (fn obj))

;; A Profile is shared by WebViews using that profile identity. Do not
;; mutate a caller-selected shared data directory. QueryInterface and
;; get_Profile both return owned interface references.
;; Return applied / unsupported / shared / failed, not a blanket success.
(define (apply-page-theme! wv mode)
  (define cwv (win:webview-cwv-box wv))
  (cond
    [(not (win:webview-isolated-profile? wv)) 'shared]
    [(not cwv) 'unsupported]
    [else
     (define qi
       (cast (vtfn cwv 0)
             _fpointer
             (_fun _pointer _bytes (p : (_ptr o _pointer)) -> (hr : _int32) -> (values hr p))))
     (define-values (hr extended) (qi cwv IID-CoreWebView2-13))
     (cond
       [(= hr E_NOINTERFACE) 'unsupported]
       [(or (negative? hr) (not extended)) 'failed]
       [else
        (dynamic-wind
         void
         (lambda ()
           (define-values (profile-hr profile) (call-with-out extended 105))
           (cond
             [(or (negative? profile-hr) (not profile)) 'failed]
             [else
              (dynamic-wind void
                            (lambda ()
                              (define put
                                (cast (vtfn profile 9) _fpointer (_fun _pointer _int32 -> _int32)))
                              (define scheme
                                (if (high-contrast-or-unknown?)
                                    0
                                    (case mode
                                      [(light) 1]
                                      [(dark) 2]
                                      [else 0])))
                              (if (negative? (put profile scheme)) 'failed 'applied))
                            (lambda () (release-com! profile)))]))
         (lambda () (release-com! extended)))])]))

;; Desktop shell defaults (#266): a Glaze window is an application, not a
;; browser tab. Unless the window was opened with devtools?, drop Ctrl+wheel
;; zoom, pinch zoom, swipe navigation and the default context menu before the
;; first navigation. Slots verified against WebView2.h 1.0.2903.40
;; (Microsoft.Web.WebView2 nupkg): ICoreWebView2.get_Settings = 3;
;; ICoreWebView2Settings.put_IsZoomControlEnabled = 18,
;; put_AreDefaultContextMenusEnabled = 14; ICoreWebView2Settings6 (own
;; vtable, reached through QueryInterface) put_IsPinchZoomEnabled = 30,
;; put_IsSwipeNavigationEnabled = 32. Older runtimes without Settings6 keep
;; the first two settings; nothing here is allowed to fail startup.
(define IID-Settings6
  (bytes #xac #x3a #xcb #x11 #xc8 #x9b #xb8 #x43 #x83 #xbf #xf4 #x07 #x53 #x71 #x4f #x87))

(define (put-com-bool! obj index value)
  ((cast (vtfn obj index) _fpointer (_fun _pointer _int32 -> _int32)) obj (if value 1 0)))

(define (apply-shell-defaults! cwv devtools?)
  (define-values (hr settings) (call-with-out cwv 3))
  (cond
    [(or (negative? hr) (not settings)) (void)]
    [else
     (dynamic-wind
      void
      (lambda ()
        (put-com-bool! settings 18 devtools?) ; IsZoomControlEnabled
        (put-com-bool! settings 14 devtools?) ; AreDefaultContextMenusEnabled
        (define qi
          (cast (vtfn settings 0)
                _fpointer
                (_fun _pointer _bytes (p : (_ptr o _pointer)) -> (r : _int32) -> (values r p))))
        (define-values (hr6 settings6) (qi settings IID-Settings6))
        (unless (or (negative? hr6) (not settings6))
          (dynamic-wind void
                        (lambda ()
                          (put-com-bool! settings6 30 devtools?) ; IsPinchZoomEnabled
                          (put-com-bool! settings6 32 devtools?)) ; IsSwipeNavigationEnabled
                        (lambda () (release-com! settings6)))))
      (lambda () (release-com! settings)))]))

(define (cwv-getter idx) ; LPCWSTR-returning getters (get_Source / get_DocumentTitle)
  (lambda (cwv)
    (and cwv
         (let ()
           (define fn
             (cast (vtfn cwv idx)
                   _fpointer
                   (_fun _pointer (p : (_ptr o _pointer)) -> (r : _int32) -> (values r p))))
           (define-values (hr p) (fn cwv))
           (and (= hr S_OK) (take-com-wstr p))))))

;; ---- native transport (docs/architecture.md) ----
;; vtable indices verified against the official WebView2.h (Microsoft.Web.
;; WebView2 nupkg): ICoreWebView2 PostWebMessageAsJson = 32,
;; add_WebMessageReceived = 34, add_WebResourceRequested = 55,
;; AddWebResourceRequestedFilter = 57; WebMessageReceivedEventArgs
;; TryGetWebMessageAsString = 5; WebResourceRequestedEventArgs get_Request
;; = 3 / put_Response = 5; WebResourceRequest get_Uri = 3; Environment
;; CreateWebResourceResponse = 4.
;;
;; The resource filter and both event handlers are registered in the
;; controller callback BEFORE the first navigation; the page then loads
;; from glaze://app/ and never sees the loopback server. Deliveries
;; (GLZ1 responses, event batches) are queued and posted from the window's
;; own pump thread via PostWebMessageAsJson.

;; COM interface out parameters carry a caller-owned reference.
(define (release-com! obj)
  (when obj
    (define release (cast (vtfn obj 2) _fpointer (_fun _pointer -> _uint32)))
    (release obj))
  (void))

(define (win-scheme-url args)
  (define-values (hr req) (call-with-out args 3)) ; get_Request
  (and (= hr S_OK)
       req
       (dynamic-wind void
                     (lambda () ((cwv-getter 3) req)) ; get_Uri
                     (lambda () (release-com! req)))))

(define (win-scheme-serve! wiring args)
  (trace "scheme: enter")
  (define transport (native-wiring-transport wiring))
  (define env (native-wiring-env wiring))
  (trace "scheme: wiring ok, env=~s" (and env #t))
  (define (respond! mime data [status 200])
    (trace "scheme: respond mime=~a len=~a" (bytes->string/latin-1 mime) (bytes-length data))
    (define make-resp
      (cast (vtfn env 4)
            _fpointer
            (_fun _pointer
                  _pointer
                  _int
                  _pointer
                  _pointer
                  (p : (_ptr o _pointer))
                  ->
                  (r : _int32)
                  ->
                  (values r p))))
    (define headers
      (apply string-append
             "Content-Type: "
             (bytes->string/latin-1 mime)
             "\r\nX-Content-Type-Options: nosniff"
             (for/list ([entry (in-list (native-transport-csp-headers transport))])
               (string-append "\r\n" (car entry) ": " (cdr entry)))))
    (define stream (and SHCreateMemStream (SHCreateMemStream data (bytes-length data))))
    (unless stream
      (error 'win-scheme-serve! "SHCreateMemStream failed"))
    (dynamic-wind
     void
     (lambda ()
       (define-values (hr resp)
         (call-with-wstr headers
                         (lambda (headers-ptr)
                           (call-with-wstr (if (= status 200) "OK" "Not Found")
                                           (lambda (reason-ptr)
                                             (make-resp env stream status reason-ptr headers-ptr))))))
       (unless (and (= hr S_OK) resp)
         (error 'win-scheme-serve!
                "CreateWebResourceResponse failed: 0x~x"
                (bitwise-and hr #xffffffff)))
       (dynamic-wind
        void
        (lambda ()
          (define put (cast (vtfn args 5) _fpointer (_fun _pointer _pointer -> _int32)))
          (define put-hr (put args resp))
          (when (negative? put-hr)
            (error 'win-scheme-serve! "put_Response failed: 0x~x" (bitwise-and put-hr #xffffffff))))
        (lambda () (release-com! resp))))
     (lambda () (release-com! stream))))
  (define (respond-status! code)
    (respond! #"text/plain; charset=utf-8" (string->bytes/utf-8 (format "~a" code)) code))
  (with-handlers ([exn:fail? (lambda (e)
                               (log "scheme: EXN ~a" (exn-message e))
                               ((current-glaze-error-reporter) e "glz1:scheme")
                               (respond-status! 404))])
    (define url (win-scheme-url args))
    (trace "scheme: url=~s" url)
    (define segments (native-scheme-segments url))
    (cond
      [(not segments) (respond-status! 404)]
      [(equal? segments '("glaze" "api.js"))
       (native-transport-count-resource! transport)
       (respond! #"application/javascript; charset=utf-8"
                 (string->bytes/utf-8 (native-api-client-js (native-transport-routes transport))))]
      [(equal? segments '("glaze" "api.d.ts"))
       (native-transport-count-resource! transport)
       (respond! #"application/typescript; charset=utf-8"
                 (string->bytes/utf-8 (generate-api-declarations
                                       (native-transport-routes transport))))]
      ;; The bridge surface (/glaze/*) is message-handler-only here; never
      ;; fall back to index.html for it.
      [(and (pair? segments) (string=? (first segments) "glaze")) (respond-status! 404)]
      [else
       (define-values (mime data) (static-resource (native-transport-public-dir transport) segments))
       (if mime
           (begin
             (native-transport-count-resource! transport)
             (respond! mime data))
           (respond-status! 404))])))

(define (win-handle-message! wiring args)
  (trace "message: enter")
  (define transport (native-wiring-transport wiring))
  (define fn
    (cast (vtfn args 5) ; TryGetWebMessageAsString
          _fpointer
          (_fun _pointer (p : (_ptr o _pointer)) -> (r : _int32) -> (values r p))))
  (define-values (hr p) (fn args))
  (trace "message: hr=0x~x" (bitwise-and hr #xffffffff))
  (when (= hr S_OK)
    (define text (take-com-wstr p))
    (when (string? text)
      (trace "message: envelope received")
      ;; WebView2 invokes this on a COM/FFI callback stack. Enqueuing via
      ;; async-channel-put may yield inside Racket atomic mode and abort the
      ;; process; stash here and forward from the full Racket pump thread.
      (native-transport-message-deferred! transport text))))

(struct native-wiring (transport env) #:transparent)

;; Queue only message data, not borrowed COM pointers. Resolve the
;; interface on the pump thread and discard deliveries after close.
(define (drain-deliveries! wv)
  (define queue (win:webview-deliver-queue wv))
  (let loop ()
    (define js (and queue (async-channel-try-get queue)))
    (when js
      (define cwv (win:webview-cwv-box wv))
      (when (and cwv (not (unbox (win:webview-closed?-box wv))))
        (with-handlers ([exn:fail? (lambda (e) (log "deliver: EXN ~a" (exn-message e)))])
          (cond
            [(pair? js)
             ;; webview-eval! entry (cdr is the caller's script, run as is).
             ;; ICoreWebView2.ExecuteScript = 29 (WebView2.h 1.0.2903.40:
             ;; AddScriptToExecuteOnDocumentCreated 24, Remove… 25,
             ;; ExecuteScript 26 in the header's own IUnknown-less order, plus
             ;; the three IUnknown slots). No completion handler.
             (define exec (cast (vtfn cwv 29) _fpointer (_fun _pointer _pointer _pointer -> _int32)))
             (call-with-wstr (cdr js) (lambda (script) (exec cwv script #f)))]
            [else
             (define post (cast (vtfn cwv 32) _fpointer (_fun _pointer _pointer -> _int32)))
             ;; PostWebMessageAsJson consumes a borrowed input string.
             ;; Keep it alive for the synchronous COM call, then free it
             ;; even if the call raises.
             (define hr
               (call-with-wstr (native-delivery-json js) (lambda (payload) (post cwv payload))))
             (trace "deliver: post hr=0x~x" (bitwise-and hr #xffffffff))])))
      (loop))))

(define (open-webview url
                      #:title [title "Glaze"]
                      #:width [width 1024]
                      #:height [height 768]
                      #:devtools? [devtools? #f]
                      #:appearance [appearance 'system]
                      #:native-transport [native-transport #f]
                      #:before-close [before-close void]
                      #:on-close [on-close (lambda () (void))])
  (unless (supported?)
    (error 'open-webview "WebView2 backend unavailable"))
  (when native-transport
    (unless (native-transport? native-transport)
      (raise-argument-error 'open-webview "native-transport?" native-transport)))
  (ensure-webview-apartment!)

  (define configured-data-dir (getenv "GLAZE_WEBVIEW2_DATA_DIR"))
  ;; Capture on the initiating Racket thread. Native callbacks may be
  ;; dispatched by another window's Racket pump on the same OS thread.
  (define injected-abort (abort-startup-after-request))
  (define wv
    (win:webview (box #f)
                 #f
                 #f
                 #f
                 url
                 (box #f)
                 (box #f)
                 (box #f)
                 (box #f)
                 #f
                 (make-semaphore 0)
                 #f
                 (make-async-channel #f)
                 before-close
                 on-close
                 appearance
                 (not configured-data-dir)
                 (box #f)
                 #f
                 #f))
  (define instance (GetModuleHandleW #f))

  ;; controller callback: retain controller, adopt CoreWebView2, Navigate,
  ;; signal ready. WebView2 refuses top-level navigation to custom schemes
  ;; (the reason Tauri uses http://tauri.localhost on Windows), so the page
  ;; loads from http://glaze.localhost/ and the resource filter intercepts
  ;; it before any network access.
  (define initial-url
    (if native-transport
        (native-origin-url url)
        url))
  (define (make-ctrl-handler)
    (make-com-handler
     IID-CtrlHandler
     (lambda (errcode controller)
       (with-handlers ([exn:fail? (lambda (e) (set-box! (win:webview-error-box wv) e))])
         (cond
           ;; Teardown race (glaze#146): destroying the parent HWND aborts
           ;; in-flight controller work and the runtime delivers E_ABORT
           ;; through this callback. Once the window is marked closed that
           ;; abort is expected teardown, not a creation failure.
           [(unbox (win:webview-closed?-box wv))
            ;; The callback borrows the incoming reference. Close a late successful
            ;; controller without retaining it or wiring the application bridge.
            (when (and (= errcode S_OK) controller)
              (define close-ctrl (cast (vtfn controller 24) _fpointer (_fun _pointer -> _int32)))
              (close-ctrl controller))
            (set! late-controller-callbacks (add1 late-controller-callbacks))
            (log "late controller callback ignored during teardown")]
           [(or (not (= errcode S_OK)) (not controller))
            (begin
              (log "controller callback error 0x~x" (bitwise-and errcode #xffffffff))
              (set-box! (win:webview-error-box wv)
                        (exn:fail (format "open-webview: CreateController failed: 0x~x"
                                          (bitwise-and errcode #xffffffff))
                                  (current-continuation-marks))))]
           [else
            (let ()
              ;; AddRef retains the borrowed controller beyond the callback.
              (define addref (cast (vtfn controller 1) _fpointer (_fun _pointer -> _uint32)))
              (addref controller)
              (set-win:webview-controller-box! wv controller)
              (define-values (hr cwv) (call-with-out controller 25)) ; get_CoreWebView2
              (if (or (not (= hr S_OK)) (not cwv))
                  (begin
                    (log "get_CoreWebView2 failed 0x~x" (bitwise-and hr #xffffffff))
                    (set-box! (win:webview-error-box wv)
                              (exn:fail (format "open-webview: get_CoreWebView2 failed: 0x~x"
                                                (bitwise-and hr #xffffffff))
                                        (current-continuation-marks))))
                  (let ()
                    ;; get_CoreWebView2 supplies an owned out reference.
                    (set-win:webview-cwv-box! wv cwv)
                    (apply-shell-defaults! cwv devtools?)
                    (define page-theme (apply-page-theme! wv (win:webview-appearance wv)))
                    (when (eq? page-theme 'failed)
                      (log "initial WebView2 profile appearance failed; retaining native caption"))
                    ;; Size the WebView to the client area (put_Bounds = 6);
                    ;; without this the controller keeps default bounds.
                    (define rc (make-RECT 0 0 0 0))
                    (GetClientRect (unbox (win:webview-hwnd-box wv)) rc)
                    (define put-bounds
                      (cast (vtfn controller 6) _fpointer (_fun _pointer _RECT -> _int32)))
                    (put-bounds controller (make-RECT 0 0 (RECT-right rc) (RECT-bottom rc)))
                    ;; Native transport: bootstrap + scheme filter + both
                    ;; event handlers must be in place BEFORE the first
                    ;; navigation, so the page never touches a TCP port.
                    (when native-transport
                      (trace "native: registering handlers")
                      (define wiring (native-wiring native-transport (win:webview-environment wv)))
                      ;; AddScriptToExecuteOnDocumentCreated(script,
                      ;; handler) — the completion handler is a third [in]
                      ;; parameter (nullable); omitting it made WebView2 read
                      ;; a garbage stack value and call it later: segfault.
                      (define add-script
                        (cast (vtfn cwv 27) _fpointer (_fun _pointer _pointer _pointer -> _int32)))
                      (add-script cwv (wstr native-bootstrap-js) #f)
                      (define add-filter
                        (cast (vtfn cwv 57) _fpointer (_fun _pointer _pointer _int -> _int32)))
                      (call-with-wstr "http://glaze.localhost/*"
                                      (lambda (p) (add-filter cwv p 0))) ; WEB_RESOURCE_CONTEXT_ALL
                      (define wrr-handler
                        (make-com-event-handler IID-WebResourceHandler
                                                (lambda (_sender args)
                                                  (unless (unbox (win:webview-closed?-box wv))
                                                    (win-scheme-serve! wiring args)))))
                      (trace "native: script+filter done")
                      (register-com-event! cwv 55 wrr-handler)
                      (trace "native: wrr added")
                      (define wmr-handler
                        (make-com-event-handler IID-WebMessageHandler
                                                (lambda (_sender args)
                                                  (unless (unbox (win:webview-closed?-box wv))
                                                    (win-handle-message! wiring args)))))
                      (register-com-event! cwv 34 wmr-handler)
                      (native-transport-set-deliver!
                       native-transport
                       (lambda (js)
                         (unless (unbox (win:webview-closed?-box wv))
                           (async-channel-put (win:webview-deliver-queue wv) js)))))
                    (define nav (cast (vtfn cwv 5) _fpointer (_fun _pointer _pointer -> _int32)))
                    (define nav-hr (call-with-wstr initial-url (lambda (p) (nav cwv p))))
                    (trace "Navigate hr=0x~x" (bitwise-and nav-hr #xffffffff))
                    (cond
                      [(negative? nav-hr)
                       (set-box! (win:webview-error-box wv)
                                 (exn:fail (format "open-webview: Navigate failed: 0x~x"
                                                   (bitwise-and nav-hr #xffffffff))
                                           (current-continuation-marks)))]
                      [else
                       (when devtools?
                         (define od (cast (vtfn cwv 51) _fpointer (_fun _pointer -> _int32)))
                         (od cwv))
                       (set-box! (win:webview-ready?-box wv) #t)]))))])))))

  ;; env handler: immediately CreateController. The environment is AddRef'd
  ;; and shared with the controller callback (CreateWebResourceResponse
  ;; needs it to build scheme responses).
  (define (make-env-handler)
    (make-com-handler
     IID-EnvHandler
     (lambda (errcode env)
       (cond
         [(unbox (win:webview-closed?-box wv))
          ;; Never create a controller using the destroyed parent HWND.
          (set! late-environment-callbacks (add1 late-environment-callbacks))
          (log "late environment callback ignored during teardown")]
         [(or (not (= errcode S_OK)) (not env))
          (log "environment callback error 0x~x" (bitwise-and errcode #xffffffff))
          (set-box! (win:webview-error-box wv)
                    (exn:fail (format "open-webview: CreateEnvironment failed: 0x~x"
                                      (bitwise-and errcode #xffffffff))
                              (current-continuation-marks)))]
         [else
          (define addref (cast (vtfn env 1) _fpointer (_fun _pointer -> _uint32)))
          (addref env)
          (set-win:webview-environment! wv env)
          (define create-ctrl
            (cast (vtfn env 3) _fpointer (_fun _pointer _pointer _pointer -> _int32)))
          (define hr
            (call-with-owned-handler (make-ctrl-handler)
                                     (lambda (handler)
                                       (create-ctrl env (unbox (win:webview-hwnd-box wv)) handler))))
          (cond
            [(not (= hr S_OK))
             (set-box! (win:webview-error-box wv)
                       (exn:fail (format "open-webview: CreateController request failed: 0x~x"
                                         (bitwise-and hr #xffffffff))
                                 (current-continuation-marks)))]
            [(eq? injected-abort 'controller)
             (set-box! (win:webview-error-box wv)
                       (exn:fail "test: abort after controller request"
                                 (current-continuation-marks)))])]))))

  ;; Init runs on the calling thread so COM callbacks fire during our own
  ;; PeekMessage pump.
  (define (do-init)
    (with-handlers ([exn:fail? (lambda (e) (set-box! (win:webview-error-box wv) e))])
      ;; RegisterClassExW borrows the WNDCLASSEXW only for the call.
      ;; The process-lifetime class name and WndProc are retained separately.
      (define small-icon-size
        (if GetSystemMetrics
            (GetSystemMetrics SM_CXSMICON)
            16))
      (define big-icon (load-app-icon instance 0 0 (bitwise-ior LR_DEFAULTSIZE LR_SHARED)))
      (define small-icon
        (load-app-icon instance
                       small-icon-size
                       (if GetSystemMetrics
                           (GetSystemMetrics SM_CYSMICON)
                           16)
                       LR_SHARED))
      (define wc
        (cast (malloc (ctype-sizeof _WNDCLASSEXW) 'raw _pointer) _pointer _WNDCLASSEXW-pointer))
      (dynamic-wind void
                    (lambda ()
                      (memset wc 0 (ctype-sizeof _WNDCLASSEXW))
                      (set-WNDCLASSEXW-cbSize! wc (ctype-sizeof _WNDCLASSEXW))
                      (set-WNDCLASSEXW-lpfnWndProc! wc wndproc-cptr)
                      (set-WNDCLASSEXW-hInstance! wc instance)
                      (set-WNDCLASSEXW-lpszClassName! wc class-name)
                      ;; Class icons are shared (LR_SHARED), so Windows owns their lifetime.
                      (set-WNDCLASSEXW-hIcon! wc big-icon)
                      (set-WNDCLASSEXW-hIconSm! wc small-icon)
                      (RegisterClassExW wc))
                    (lambda () (free wc)))
      (unless big-icon
        (log "warning: no APPLICATION icon group in the executable; window uses the default icon"))

      (define hwnd
        (call-with-wstr title
                        (lambda (title-ptr)
                          (CreateWindowExW 0
                                           class-name
                                           title-ptr
                                           WS_OVERLAPPEDWINDOW
                                           CW_USEDEFAULT
                                           CW_USEDEFAULT
                                           width
                                           height
                                           0
                                           #f
                                           instance
                                           #f))))
      (unless hwnd
        (error 'open-webview "CreateWindowExW failed"))
      (set-box! (win:webview-hwnd-box wv) hwnd)
      (unless (apply-titlebar-theme! hwnd appearance)
        ;; No controller or close callback has been registered yet.
        (DestroyWindow-maybe hwnd)
        (set-box! (win:webview-hwnd-box wv) #f)
        (error 'open-webview "requested Windows title bar appearance unavailable"))
      (hash-set! wndprocs (cast hwnd _pointer _uintptr) wv)
      (ShowWindow hwnd SW_SHOW)

      (define data-folder (wstr (path->string (new-webview2-data-folder configured-data-dir))))
      (define env-options
        (and (allow-programmatic-playback?)
             CoTaskMemAlloc
             (make-environment-options "--autoplay-policy=no-user-gesture-required")))
      (define hr
        (call-with-owned-handler
         env-options
         (lambda (options)
           (call-with-owned-handler
            (make-env-handler)
            (lambda (handler)
              ;; Test cancellation must be visible before the native call:
              ;; WebView2 may invoke its completion inline. Submit the real
              ;; request anyway to exercise the closed-window callback gate.
              (when (eq? injected-abort 'environment)
                (set-box! (win:webview-closed?-box wv) #t))
              (CreateCoreWebView2EnvironmentWithOptions #f data-folder options handler))))))
      (unless (= (bitwise-and hr #xffffffff) 0)
        (error 'open-webview
               "CreateCoreWebView2Environment failed: 0x~x"
               (bitwise-and hr #xffffffff)))

      (when (eq? injected-abort 'environment)
        (error 'open-webview "test: abort after environment request"))

      ;; Pump until the controller callback signals ready (or timeout).
      ;; One scratch MSG per pump, not one allocation per polling iteration.
      (define msg (malloc (ctype-sizeof _MSG) 'atomic))
      (let loop ([deadline (+ (current-inexact-milliseconds) 15000)])
        (unless (or (unbox (win:webview-ready?-box wv))
                    (unbox (win:webview-error-box wv))
                    (unbox (win:webview-closed?-box wv))
                    (unbox (win:webview-close-requested?-box wv))
                    (> (current-inexact-milliseconds) deadline))
          (when (PeekMessageW msg #f 0 0 PM_REMOVE)
            (TranslateMessage msg)
            (DispatchMessageW msg))
          (sleep 0.02)
          (loop deadline)))))

  (set-win:webview-activity! wv (com-apartment-hold! webview-apartment 'window))
  (do-init)
  (define init-error (unbox (win:webview-error-box wv)))
  (when (or init-error
            (unbox (win:webview-closed?-box wv))
            (unbox (win:webview-close-requested?-box wv))
            (not (unbox (win:webview-ready?-box wv))))
    ;; Mark closed before teardown so late E_ABORT callbacks are harmless.
    ;; Failed creation must not invoke the application's normal on-close.
    (set-box! (win:webview-closed?-box wv) #t)
    (define hwnd (unbox (win:webview-hwnd-box wv)))
    (when hwnd
      (hash-remove! wndprocs (cast hwnd _pointer _uintptr)))
    (define teardown-ok?
      (with-handlers ([exn:fail? (lambda (e)
                                   (log "startup teardown: ~a" (exn-message e))
                                   #f)])
        (teardown-controller! wv)
        #t))
    (define destroyed? (or (not hwnd) (and DestroyWindow (DestroyWindow hwnd))))
    (when destroyed?
      (set-box! (win:webview-hwnd-box wv) #f))
    (when (and teardown-ok? destroyed?)
      (release-window-activity! wv))
    ;; Failure latency is independent of when the runtime eventually
    ;; releases its asynchronous creation references.
    (ensure-late-completion-pump!)
    (cond
      [init-error (raise init-error)]
      [(unbox (win:webview-close-requested?-box wv))
       (error 'open-webview "WebView2 window closed during initialization")]
      [else (error 'open-webview "WebView2 controller initialization timed out")]))

  ;; Spawn a thread for the ongoing message pump. Deliveries ride the same
  ;; loop: PostWebMessageAsJson from the thread that services this window.
  (define (pump-loop)
    (define msg (malloc (ctype-sizeof _MSG) 'atomic))
    (let loop ()
      (unless (unbox (win:webview-closed?-box wv))
        (when (PeekMessageW msg #f 0 0 PM_REMOVE)
          (TranslateMessage msg)
          (DispatchMessageW msg))
        (when (and (unbox (win:webview-close-requested?-box wv))
                   (not (unbox (win:webview-closed?-box wv))))
          (with-handlers ([exn:fail? (lambda (e) ((current-glaze-error-reporter) e "webview:close"))])
            (close wv)))
        (when (and (not (unbox (win:webview-closed?-box wv)))
                   (unbox (win:webview-theme-dirty?-box wv)))
          (set-box! (win:webview-theme-dirty?-box wv) #f)
          (when (eq? (apply-page-theme! wv (win:webview-appearance wv)) 'failed)
            (log "WebView2 profile appearance refresh failed")))
        ;; The same discipline as WKWebView: never invoke the blocking
        ;; transport inbox from a COM callback stack.
        (when (and native-transport (not (unbox (win:webview-closed?-box wv))))
          (for ([raw (in-list (native-transport-take-deferred! native-transport))]
                #:break (unbox (win:webview-closed?-box wv)))
            (native-transport-message! native-transport raw)))
        (drain-deliveries! wv)
        (sleep 0.01)
        (loop))))
  (set-win:webview-thread! wv (thread pump-loop))
  wv)

(define (release-window-activity! wv)
  (define activity (win:webview-activity wv))
  (when activity
    (com-apartment-release! webview-apartment activity)
    (set-win:webview-activity! wv #f)))

;; The private pre-close callback saves geometry while the HWND is valid.
;; Publish native completion before the public callback, which may
;; synchronously request application shutdown or re-enter close.
(define (finish-close! wv)
  (define destroyed? #f)
  (dynamic-wind
   void
   (lambda ()
     (dynamic-wind void
                   (lambda () ((win:webview-before-close wv)))
                   (lambda ()
                     (dynamic-wind void
                                   (lambda () (teardown-controller! wv))
                                   (lambda ()
                                     (define hwnd (unbox (win:webview-hwnd-box wv)))
                                     (set! destroyed?
                                           (or (not hwnd) (and DestroyWindow (DestroyWindow hwnd))))))
                     (when destroyed?
                       (release-window-activity! wv)))))
   (lambda ()
     (dynamic-wind
      void
      (lambda ()
        (dynamic-wind void
                      ensure-late-completion-pump!
                      (lambda ()
                        ;; Completion means the teardown attempt returned,
                        ;; not that native ownership was necessarily retired.
                        (call-as-atomic (lambda ()
                                          (set-win:webview-close-owner! wv #f)
                                          (semaphore-post (win:webview-native-close-done wv)))))))
      (win:webview-on-close wv)))))

(define (close wv)
  (define callback? (in-atomic-mode?))
  (define action
    (call-as-atomic (lambda ()
                      (cond
                        [(unbox (win:webview-closed?-box wv))
                         (cond
                           [(or callback?
                                (eq? (win:webview-close-owner wv) (current-thread))
                                (not (win:webview-close-owner wv)))
                            'done]
                           ;; Capture the owner while selecting the wait action. It can
                           ;; finish or die as soon as the atomic section ends.
                           [else (win:webview-close-owner wv)])]
                        [callback?
                         (set-box! (win:webview-close-requested?-box wv) #t)
                         'deferred]
                        [else
                         (set-win:webview-close-owner! wv (current-thread))
                         (set-box! (win:webview-closed?-box wv) #t)
                         'close]))))
  (cond
    [(thread? action)
     (unless (eq? (wait-for-close-completion (win:webview-native-close-done wv) action) 'completed)
       ;; A dead owner may have detached only some native interfaces.
       ;; Do not assume a second Close or Release is safe.
       (error 'webview-close "native close owner terminated before teardown completion"))]
    [(eq? action 'close)
     (finish-close! wv)
     (define pump (win:webview-thread wv))
     (when (and pump (not (eq? (current-thread) pump)))
       (sync/timeout 1 (thread-dead-evt pump)))]
    [else (void)]))

;; Post-open Navigate against the retained ICoreWebView2 (same STA thread).
(define (navigate wv url)
  (set-win:webview-url! wv url)
  (define cwv (win:webview-cwv-box wv))
  (when cwv
    (define nav (cast (vtfn cwv 5) _fpointer (_fun _pointer _pointer -> _int32)))
    (call-with-wstr url (lambda (p) (nav cwv p)))))

;; Verification APIs: synchronous getters against the retained interface.
(define title (lambda (wv) ((cwv-getter 48) (win:webview-cwv-box wv)))) ; get_DocumentTitle
(define url (lambda (wv) ((cwv-getter 4) (win:webview-cwv-box wv)))) ; get_Source

;; Window capture is owned by glaze/private/windows-capture (glaze#140):
;; PrintWindow into a top-down DIB, then a BMP whose rows are stored in
;; bottom-up file order. A closed window or a failed stage returns #f after
;; logging the underlying reason.
(define (capture! wv [dest #f])
  (and (not (unbox (win:webview-closed?-box wv)))
       (let ([hwnd (unbox (win:webview-hwnd-box wv))])
         (and hwnd
              (with-handlers ([exn:fail? (lambda (e)
                                           (log "capture failed: ~a" (exn-message e))
                                           #f)])
                (capture-window->png hwnd dest))))))

;; ---- window controls ----
;; ---- window controls ----
(define SetWindowTextW
  (get-ffi-obj "SetWindowTextW" user32 (_fun _pointer _pointer -> _bool) (lambda () #f)))
(define SetWindowPos
  (get-ffi-obj "SetWindowPos"
               user32
               (_fun _pointer _pointer _int _int _int _int _uint -> _bool)
               (lambda () #f)))
(define GetWindowRect
  (get-ffi-obj "GetWindowRect" user32 (_fun _pointer _RECT-pointer -> _bool) (lambda () #f)))
(define GetWindowPlacement
  (get-ffi-obj "GetWindowPlacement"
               user32
               (_fun _pointer _WINDOWPLACEMENT-pointer -> _bool)
               (lambda () #f)))
(define SetWindowPlacement
  (get-ffi-obj "SetWindowPlacement"
               user32
               (_fun _pointer _WINDOWPLACEMENT-pointer -> _bool)
               (lambda () #f)))
(define IsZoomed (get-ffi-obj "IsZoomed" user32 (_fun _pointer -> _bool) (lambda () #f)))
(define GetSystemMetrics (get-ffi-obj "GetSystemMetrics" user32 (_fun _int -> _int) (lambda () #f)))
(define GetWindowLongPtrW
  (get-ffi-obj "GetWindowLongPtrW" user32 (_fun _pointer _int -> _intptr) (lambda () #f)))
(define SetWindowLongPtrW
  (get-ffi-obj "SetWindowLongPtrW" user32 (_fun _pointer _int _intptr -> _intptr) (lambda () #f)))

(define SWP_NOMOVE #x0002)
(define SWP_NOZORDER #x0004)
(define SM_CXSCREEN 0)
(define SM_CYSCREEN 1)
(define SM_XVIRTUALSCREEN 76)
(define SM_YVIRTUALSCREEN 77)
(define SM_CXVIRTUALSCREEN 78)
(define SM_CYVIRTUALSCREEN 79)
(define GWL_STYLE -16)
(define WS_MAXIMIZEBOX #x00010000)
(define WS_MINIMIZEBOX #x00020000)
(define SW_MAXIMIZE 3)
(define SW_RESTORE 9)
(define SW_SHOWNORMAL 1)

(define (set-appearance! wv mode)
  (define hwnd (win:webview-hwnd wv))
  (and hwnd
       (not (unbox (win:webview-closed?-box wv)))
       (cond
         [(apply-titlebar-theme! hwnd mode)
          (define result (apply-page-theme! wv mode))
          (cond
            [(eq? result 'failed)
             (apply-titlebar-theme! hwnd (win:webview-appearance wv))
             (apply-page-theme! wv (win:webview-appearance wv))
             #f]
            [else
             (set-win:webview-appearance! wv mode)
             #t])]
         [else
          ;; A partial DWM update may have reset the previous caption colors.
          ;; Restore the last accepted request, subject to accessibility.
          (apply-titlebar-theme! hwnd (win:webview-appearance wv))
          #f])))

(define (set-title! wv t)
  (define hwnd (unbox (win:webview-hwnd-box wv)))
  (and hwnd SetWindowTextW (call-with-wstr t (lambda (p) (SetWindowTextW hwnd p)))))

;; Run `script` in the page. The call is queued and executed by the window's
;; pump thread (COM apartment discipline); #t means it was queued.
(define (eval-js! wv script)
  (and (win:webview-deliver-queue wv)
       (not (unbox (win:webview-closed?-box wv)))
       (begin
         (async-channel-put (win:webview-deliver-queue wv) (cons 'eval script))
         #t)))

(define (set-size! wv width height)
  (define hwnd (unbox (win:webview-hwnd-box wv)))
  (and hwnd
       SetWindowPos
       (SetWindowPos hwnd #f 0 0 width height (bitwise-ior SWP_NOMOVE SWP_NOZORDER))))

(define (set-fullscreen! wv on?)
  (define hwnd (unbox (win:webview-hwnd-box wv)))
  (and hwnd ShowWindow (ShowWindow hwnd (if on? SW_MAXIMIZE SW_RESTORE))))

(define (geometry wv)
  (define hwnd (unbox (win:webview-hwnd-box wv)))
  (and hwnd
       (let* ([placement (make-WINDOWPLACEMENT (ctype-sizeof _WINDOWPLACEMENT)
                                               0
                                               0
                                               (make-POINT 0 0)
                                               (make-POINT 0 0)
                                               (make-RECT 0 0 0 0)
                                               (make-RECT 0 0 0 0))]
              [placement-ok? (and GetWindowPlacement (GetWindowPlacement hwnd placement))]
              [rect (if placement-ok?
                        (WINDOWPLACEMENT-rcNormalPosition placement)
                        (make-RECT 0 0 0 0))]
              [rect-ok? (or placement-ok? (and GetWindowRect (GetWindowRect hwnd rect)))])
         (and rect-ok?
              (list (RECT-left rect)
                    (RECT-top rect)
                    (- (RECT-right rect) (RECT-left rect))
                    (- (RECT-bottom rect) (RECT-top rect))
                    (and IsZoomed (IsZoomed hwnd) #t))))))

(define (set-geometry! wv x y width height maximized?)
  (define hwnd (unbox (win:webview-hwnd-box wv)))
  (and hwnd
       (let ([placement (make-WINDOWPLACEMENT (ctype-sizeof _WINDOWPLACEMENT)
                                              0
                                              (if maximized? SW_MAXIMIZE SW_SHOWNORMAL)
                                              (make-POINT 0 0)
                                              (make-POINT 0 0)
                                              (make-RECT x y (+ x width) (+ y height))
                                              (make-RECT 0 0 0 0))])
         (cond
           [(and GetWindowPlacement SetWindowPlacement (GetWindowPlacement hwnd placement))
            (set-WINDOWPLACEMENT-showCmd! placement (if maximized? SW_MAXIMIZE SW_SHOWNORMAL))
            (set-WINDOWPLACEMENT-rcNormalPosition! placement (make-RECT x y (+ x width) (+ y height)))
            (SetWindowPlacement hwnd placement)]
           [SetWindowPos
            (and (SetWindowPos hwnd #f x y width height SWP_NOZORDER)
                 (or (not ShowWindow) (ShowWindow hwnd (if maximized? SW_MAXIMIZE SW_RESTORE))))]
           [else #f]))))

(define (screen-area)
  (and GetSystemMetrics
       (let* ([width (GetSystemMetrics SM_CXVIRTUALSCREEN)]
              [height (GetSystemMetrics SM_CYVIRTUALSCREEN)]
              [virtual? (and (> width 0) (> height 0))])
         (list (if virtual?
                   (GetSystemMetrics SM_XVIRTUALSCREEN)
                   0)
               (if virtual?
                   (GetSystemMetrics SM_YVIRTUALSCREEN)
                   0)
               (if virtual?
                   width
                   (GetSystemMetrics SM_CXSCREEN))
               (if virtual?
                   height
                   (GetSystemMetrics SM_CYSCREEN))))))

(define SetForegroundWindow
  (get-ffi-obj "SetForegroundWindow" user32 (_fun _pointer -> _bool) (lambda () #f)))
(define (focus! wv)
  (define hwnd (unbox (win:webview-hwnd-box wv)))
  (and hwnd SetForegroundWindow (SetForegroundWindow hwnd)))

;; ---- menu bar ----
;; A Win32 HMENU attached with SetMenu; selections arrive as WM_COMMAND with
;; the menu id in LOWORD(wParam), dispatched through the window's table to the
;; Racket thunk. Accelerators are display-only here ("Ctrl+O" shows
;; right-aligned in the item; wiring real keys needs an accelerator table +
;; TranslateAccelerator in the pump — documented v1 limitation).

;; One installed menu and its callback table belong to one HWND.
(struct window-menu (handle actions) #:transparent)

(define MF_STRING #x00000000)
(define MF_SEPARATOR #x00000800)
(define MF_POPUP #x00000010)

(define CreateMenu (and user32 (get-ffi-obj "CreateMenu" user32 (_fun -> _pointer) (lambda () #f))))
(define DestroyMenu
  (and user32 (get-ffi-obj "DestroyMenu" user32 (_fun _pointer -> _bool) (lambda () #f))))
(define AppendMenuW
  (and user32
       (get-ffi-obj "AppendMenuW"
                    user32
                    (_fun _pointer _uint _uintptr _pointer -> _bool)
                    (lambda () #f))))
(define SetMenuW
  (and user32 (get-ffi-obj "SetMenu" user32 (_fun _pointer _pointer -> _bool) (lambda () #f))))
(define DrawMenuBar
  (and user32 (get-ffi-obj "DrawMenuBar" user32 (_fun _pointer -> _bool) (lambda () #f))))

(define (win-build-menu! m register!)
  (define hmenu (CreateMenu))
  (unless hmenu
    (error 'set-menu! "CreateMenu failed"))
  (with-handlers ([exn:fail? (lambda (e)
                               (DestroyMenu hmenu)
                               (raise e))])
    (for ([e (in-list (menu-items m))])
      (unless (cond
                [(menu-separator? e) (AppendMenuW hmenu MF_SEPARATOR 0 #f)]
                [else
                 (define id (register! (menu-item-action e)))
                 (define label
                   (if (menu-item-accel e)
                       (format "~a\t~a" (menu-item-label e) (menu-item-accel e))
                       (menu-item-label e)))
                 (call-with-wstr label (lambda (p) (AppendMenuW hmenu MF_STRING id p)))])
        (error 'set-menu! "AppendMenuW failed")))
    hmenu))

(define (set-menu! wv menus)
  (define hwnd (unbox (win:webview-hwnd-box wv)))
  (unless (and hwnd CreateMenu DestroyMenu AppendMenuW SetMenuW DrawMenuBar)
    (error 'set-menu! "Win32 menu API unavailable"))
  (define actions (make-hasheqv))
  (define next-id 1)
  (define (register! action)
    (when (> next-id #xFFFF)
      (error 'set-menu! "menu exceeds Win32 command ID capacity"))
    (define id next-id)
    (set! next-id (add1 next-id))
    (hash-set! actions id action)
    id)
  (define menubar (CreateMenu))
  (unless menubar
    (error 'set-menu! "CreateMenu failed"))
  (define installed? #f)
  (dynamic-wind
   void
   (lambda ()
     (for ([m (in-list menus)])
       (unless (menu? m)
         (error 'set-menu! "expected a menu? value, got: ~a" m))
       (define hsub (win-build-menu! m register!))
       (define attached? #f)
       (dynamic-wind
        void
        (lambda ()
          (unless (call-with-wstr (menu-title m)
                                  (lambda (p)
                                    (AppendMenuW menubar MF_POPUP (cast hsub _pointer _uintptr) p)))
            (error 'set-menu! "AppendMenuW submenu failed"))
          (set! attached? #t))
        (lambda ()
          (unless attached?
            (DestroyMenu hsub)))))
     (define previous (win:webview-menu-state wv))
     (unless (SetMenuW hwnd menubar)
       (error 'set-menu! "SetMenu failed"))
     ;; SetMenu does not destroy the detached old menu. The new callback
     ;; table becomes active only after installation succeeds.
     (set! installed? #t)
     (set-win:webview-menu-state! wv (window-menu menubar actions))
     (when previous
       (DestroyMenu (window-menu-handle previous)))
     ;; A redraw failure does not undo the successful SetMenu.
     (unless (DrawMenuBar hwnd)
       (error 'set-menu! "DrawMenuBar failed")))
   (lambda ()
     (unless installed?
       (DestroyMenu menubar))))
  (void))

(define (closed? wv)
  (unbox (win:webview-closed?-box wv)))
