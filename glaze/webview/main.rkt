#lang racket/base

;; Public WebView API. Opens a native OS window with an embedded WebView
;; control pointing at a URL (typically the local HTTP server Glaze started).
;; Dispatches to a platform-specific backend based on (system-type 'os):
;;   - 'windows  -> webview-windows.rkt  (Win32 window + WebView2 via COM FFI)
;;   - 'macosx   -> webview-macos.rkt    (NSWindow + WKWebView via objc FFI)
;;   - 'unix     -> webview-linux.rkt    (GtkWindow + WebKitGTK via FFI)
;;
;; Glaze is a desktop GUI framework: native WebView startup is part of the
;; application contract. There is deliberately no browser fallback. If a
;; backend or runtime dependency is unavailable, startup fails with actionable
;; platform-specific installation guidance.

(provide open-window
         open-webview
         webview-supported?
         webview-last-error
         webview-install-guidance
         webview-diagnostic
         webview?
         webview-backend
         webview-handle
         webview-close
         webview-navigate
         webview-title
         webview-url
         webview-capture!
         webview-set-title!
         webview-appearance
         webview-set-appearance!
         webview-eval!
         webview-set-size!
         webview-set-fullscreen!
         webview-window-state
         webview-set-window-state!
         webview-screen-area
         webview-save-state!
         webview-restore-state!
         webview-focus!
         webview-set-menu!
         webview-closed?
         all-webviews
         close-all-webviews!
         wait-for-webviews
         (all-from-out "../window-state.rkt"))

(require racket/match
         "../window-state.rkt"
         "startup-feedback.rkt"
         (only-in "../native-transport.rkt" native-transport?)
         (only-in "../tray/tray-protocol.rkt" menu?))

;; A webview handle wraps the backend-specific handle + the backend tag.
(struct webview (backend handle) #:transparent)

;; Keep the most recent native-backend failure so probes and higher-level
;; callers can report the real cause rather than masking it.
(define last-webview-error-box (box #f))

(define (webview-last-error)
  (unbox last-webview-error-box))

(define (remember-webview-error! e)
  (set-box! last-webview-error-box e))

(define (clear-webview-error!)
  (set-box! last-webview-error-box #f))

(define (webview-install-guidance)
  (case (system-type 'os)
    [(windows)
     (string-append
      "Windows requires Microsoft Edge WebView2 Runtime (Evergreen).\n"
      "Install or repair it, then start Glaze again:\n"
      "  winget install --id Microsoft.EdgeWebView2Runtime -e\n"
      "Official download (Evergreen Bootstrapper / Standalone Installer):\n"
      "  https://developer.microsoft.com/microsoft-edge/webview2/#download-section\n"
      "Glaze already ships WebView2Loader.dll. If the Runtime is installed, "
      "verify that the Glaze package and Racket architecture match your Windows architecture.")]
    [(unix)
     (string-append
      "Linux requires GTK 3 and WebKitGTK at runtime. Install the packages, then start Glaze again:\n"
      "  Debian/Ubuntu: sudo apt install libgtk-3-0 libwebkit2gtk-4.1-0\n"
      "  Fedora:        sudo dnf install gtk3 webkit2gtk4.1\n"
      "  Arch:          sudo pacman -S gtk3 webkit2gtk-4.1\n"
      "Glaze must also run inside a graphical desktop session (or Xvfb in CI).")]
    [(macosx)
     (string-append "WKWebView is built into macOS and normally requires no separate download.\n"
                    "Run Glaze from a logged-in graphical session. If startup still fails, "
                    "report the backend error above together with your macOS and Racket versions.")]
    [else "This operating system has no native WebView backend in Glaze."]))

(define (webview-error->message e)
  (cond
    [(exn? e) (exn-message e)]
    [(string? e) e]
    [e (format "~a" e)]
    [else "the native backend reported that it is unavailable"]))

;; The diagnostic slot can hold an exception or a string. Match the
;; normalized message, never the exception object itself.
(define (retryable-webview-error? e)
  (regexp-match? #rx"0x80004004" (webview-error->message e)))

(define (webview-diagnostic [e (webview-last-error)])
  (string-append "Native WebView could not start: "
                 (webview-error->message e)
                 "\n\n"
                 (webview-install-guidance)))

;; Every successfully opened window, weakly held: closed + collected windows
;; disappear from all-webviews on their own.
(define open-registry (make-weak-hasheq))
(define appearance-registry (make-weak-hasheq))

(define (validate-appearance who mode)
  (unless (memq mode '(system light dark))
    (raise-argument-error who "(or/c 'system 'light 'dark)" mode)))

;; Pick the backend module path for the current OS.
(define (backend-module-path)
  (case (system-type 'os)
    [(windows) 'glaze/webview/webview-windows]
    [(macosx) 'glaze/webview/webview-macos]
    [(unix) 'glaze/webview/webview-linux]
    [else 'glaze/webview/webview-stub]))

;; Publish only a fully resolved backend. A failed load must leave the
;; cache empty so a later probe can retry instead of using a partial table.
(define backend-procs (box #f))

(define (resolve-backend-table names resolve)
  (for/hash ([name (in-list names)])
    (values name (resolve name))))

(define (cached-backend-table! cache load)
  (or (unbox cache)
      (let ([table (load)])
        (set-box! cache table)
        table)))

(define (load-backend!)
  (cached-backend-table! backend-procs
                         (lambda ()
                           (define mod (backend-module-path))
                           (resolve-backend-table '(open-webview supported?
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
                                                                 closed?)
                                                  (lambda (name) (dynamic-require mod name))))))

(define (ref name)
  (hash-ref (load-backend!) name))

;; Non-throwing capability probe. A failed probe records the reason when one
;; is available; actual startup through open-window/open-webview is fail-fast.
(define (webview-supported?)
  (clear-webview-error!)
  (with-handlers ([exn:fail? (lambda (e)
                               (remember-webview-error! e)
                               #f)])
    (define supported? ((ref 'supported?)))
    (unless supported?
      (remember-webview-error!
       "the platform backend is present but its runtime dependencies are not available"))
    supported?))

;; open-window: high-level entry. Native GUI is mandatory. If the platform
;; backend cannot start, the call raises with installation/repair guidance.
(define (open-window url
                     #:title [title "Glaze"]
                     #:width [width 1024]
                     #:height [height 768]
                     #:devtools? [devtools? #f]
                     #:appearance [appearance 'system]
                     #:window-state [state-path #f]
                     #:native-transport [native-transport #f]
                     #:on-close [on-close (lambda () (void))])
  (open-webview url
                #:title title
                #:width width
                #:height height
                #:devtools? devtools?
                #:appearance appearance
                #:window-state state-path
                #:native-transport native-transport
                #:on-close on-close))

(define (open-webview url
                      #:title [title "Glaze"]
                      #:width [width 1024]
                      #:height [height 768]
                      #:devtools? [devtools? #f]
                      #:appearance [appearance 'system]
                      #:window-state [state-path #f]
                      #:native-transport [native-transport #f]
                      #:on-close [on-close (lambda () (void))])
  (validate-appearance 'open-webview appearance)
  (when native-transport
    (unless (native-transport? native-transport)
      (raise-argument-error 'open-webview "native-transport?" native-transport)))
  (clear-webview-error!)
  (define saved-state (and state-path (read-window-state state-path)))
  (define normalized-state
    (and saved-state
         (let ([area (webview-screen-area)])
           (if area
               (normalize-window-state saved-state area)
               saved-state))))
  (define handle-box (box #f))
  (define (save-before-close)
    (define handle (unbox handle-box))
    (when (and state-path handle)
      (with-handlers ([exn:fail? (lambda (error)
                                   (fprintf (current-error-port)
                                            "[glaze] could not save window state: ~a~n"
                                            (exn-message error)))])
        (define state (backend-window-state handle))
        (when state
          (write-window-state! state-path state)))))
  (define windows? (eq? (system-type 'os) 'windows))
  (define (attempt)
    (with-handlers ([exn:fail? (lambda (e)
                                 (remember-webview-error! e)
                                 #f)])
      (define actual-width
        (if normalized-state
            (window-state-width normalized-state)
            width))
      (define actual-height
        (if normalized-state
            (window-state-height normalized-state)
            height))
      (define native-open (ref 'open-webview))
      (if windows?
          ;; The Windows backend has a private geometry hook and a
          ;; post-teardown application notification. Other backends keep
          ;; the existing combined callback contract.
          (native-open url
                       #:title title
                       #:width actual-width
                       #:height actual-height
                       #:devtools? devtools?
                       #:appearance appearance
                       #:native-transport native-transport
                       #:before-close save-before-close
                       #:on-close on-close)
          (native-open url
                       #:title title
                       #:width actual-width
                       #:height actual-height
                       #:devtools? devtools?
                       #:appearance appearance
                       #:native-transport native-transport
                       #:on-close (lambda ()
                                    (save-before-close)
                                    (on-close))))))
  ;; WebView2 can abort controller creation with E_ABORT when its runtime is
  ;; still settling (a known CI-runner race, not a missing dependency). One
  ;; short retry with a fresh environment is safe; a real failure still
  ;; raises the final diagnostic.
  (define h
    (let loop ([attempts 0])
      (clear-webview-error!)
      (define result (attempt))
      (if (and (not result)
               (eq? (system-type 'os) 'windows)
               (< attempts 2)
               (retryable-webview-error? (webview-last-error)))
          (begin
            (sleep 0.75)
            (loop (add1 attempts)))
          result)))
  (cond
    [h
     (set-box! handle-box h)
     (define wv (webview (detected-backend) h))
     (hash-set! open-registry wv #t)
     (hash-set! appearance-registry wv appearance)
     (when normalized-state
       (webview-set-window-state! wv normalized-state))
     wv]
    [else
     (unless (webview-last-error)
       (remember-webview-error! "the native backend returned unavailable"))
     (define diagnostic (webview-diagnostic))
     ;; Packaged GUI apps may have no console. Show the same diagnosis in an
     ;; OS-level dialog before raising; CI/automation suppresses the dialog.
     (show-webview-startup-error! diagnostic)
     (raise-user-error 'open-webview diagnostic)]))

(define (detected-backend)
  (case (system-type 'os)
    [(windows) 'windows]
    [(macosx) 'macos]
    [(unix) 'linux]
    [else 'stub]))

(define (webview-close wv)
  ((ref 'close) (webview-handle wv)))

;; Commands on an already closed window are no-ops; never enter native code
;; with a handle whose platform objects may have been destroyed.
(define (webview-navigate wv url)
  (unless (webview-closed? wv)
    ((ref 'navigate) (webview-handle wv) url)))

;; ---- verification APIs ----
;; Observe webview state programmatically — the point is that callers (and
;; agents developing Glaze apps) can assert on what the UI is showing without
;; a human at the screen. All degrade to #f where a backend cannot provide
;; the value yet or the native window has already closed.

;; Current page title once the first navigation has committed, else #f.
(define (webview-title wv)
  (and (not (webview-closed? wv)) ((ref 'title) (webview-handle wv))))

;; Current page URL once the first navigation has committed, else #f.
(define (webview-url wv)
  (and (not (webview-closed? wv)) ((ref 'url) (webview-handle wv))))

;; Captures the window contents to a PNG. dest defaults to a fresh temp
;; file. Returns the path, or #f when the backend/window cannot be captured.
(define (webview-capture! wv [dest #f])
  (and (not (webview-closed? wv)) ((ref 'capture!) (webview-handle wv) dest)))

;; ---- window controls ----
(define (webview-appearance wv)
  (hash-ref appearance-registry wv 'system))

;; Return #t only when the backend accepts the requested appearance.
;; An unsupported request leaves the previous mode intact.
(define (webview-set-appearance! wv mode)
  (validate-appearance 'webview-set-appearance! mode)
  (and (not (webview-closed? wv))
       ((ref 'set-appearance!) (webview-handle wv) mode)
       (begin
         (hash-set! appearance-registry wv mode)
         #t)))

(define (webview-set-title! wv t)
  (unless (webview-closed? wv)
    ((ref 'set-title!) (webview-handle wv) t)))

;; Run `script` (JavaScript source text) in the page. This is the host's
;; way to reach the page without the page polling: together with the event
;; bus (bus-broadcast! -> /glaze/events) it covers "push an event" and
;; "evaluate JS". The script is queued and executed by the window's own
;; UI thread; #t means it was accepted, #f when the window is closed or
;; the backend cannot run scripts (the stub).
(define (webview-eval! wv script)
  (unless (string? script)
    (raise-argument-error 'webview-eval! "string?" script))
  (and (not (webview-closed? wv))
       (and ((ref 'eval-js!) (webview-handle wv) script) #t)))
(define (webview-set-size! wv width height)
  (unless (webview-closed? wv)
    ((ref 'set-size!) (webview-handle wv) width height)))
(define (webview-set-fullscreen! wv on?)
  (unless (webview-closed? wv)
    ((ref 'set-fullscreen!) (webview-handle wv) on?)))

(define (list->window-state value)
  (match value
    [(list x y width height maximized?)
     (and (real? x)
          (real? y)
          (real? width)
          (real? height)
          (boolean? maximized?)
          (window-state x y width height maximized?))]
    [_ #f]))

(define (backend-window-state handle)
  (list->window-state ((ref 'geometry) handle)))

(define (webview-window-state wv)
  (and (not (webview-closed? wv)) (backend-window-state (webview-handle wv))))

(define (webview-set-window-state! wv state)
  (unless (window-state? state)
    (raise-argument-error 'webview-set-window-state! "window-state?" state))
  (and (not (webview-closed? wv))
       ((ref 'set-geometry!) (webview-handle wv)
                             (window-state-x state)
                             (window-state-y state)
                             (window-state-width state)
                             (window-state-height state)
                             (window-state-maximized? state))))

(define (webview-screen-area)
  (with-handlers ([exn:fail? (lambda (_) #f)])
    (match ((ref 'screen-area))
      [(list x y width height)
       (and (real? x)
            (real? y)
            (real? width)
            (real? height)
            (> width 0)
            (> height 0)
            (screen-area x y width height))]
      [_ #f])))

(define (webview-save-state! wv path)
  (define state (webview-window-state wv))
  (and state (write-window-state! path state)))

(define (webview-restore-state! wv path)
  (define saved (read-window-state path))
  (and saved
       (let* ([area (webview-screen-area)]
              [normalized (if area
                              (normalize-window-state saved area)
                              saved)])
         (webview-set-window-state! wv normalized))))

(define (webview-focus! wv)
  (unless (webview-closed? wv)
    ((ref 'focus!) (webview-handle wv))))

;; ---- menu bar ----
;; Replace the app's custom menus with `menus` — a list of menu? values
;; (glaze/tray/tray-protocol: make-menu + make-menu-item / menu-separator,
;; with #:action thunks and optional #:accel like "Cmd+O"). Real keystroke
;; accelerators on macOS; display-only hints on Windows/Linux (v1).
(define (webview-set-menu! wv menus)
  (unless (webview-closed? wv)
    ((ref 'set-menu!) (webview-handle wv) menus)))

;; ---- multi-window ----

;; True once the window is closed (either webview-close or the OS chrome).
(define (webview-closed? wv)
  ((ref 'closed?) (webview-handle wv)))

;; All windows this process opened that have not been garbage collected.
;; Closed-but-uncollected handles report webview-closed? = #t.
(define (all-webviews)
  (for/list ([(wv _) (in-hash open-registry)])
    wv))

;; Close every open window (delivers #:on-close for each).
(define (close-all-webviews!)
  (for ([wv (in-list (all-webviews))]
        #:unless (webview-closed? wv))
    (webview-close wv)))

;; Block until every open window is closed (OS chrome closes included), or
;; until timeout-secs elapse. Returns #t when all closed, #f on timeout.
(define (wait-for-webviews [timeout-secs #f])
  (define deadline (and timeout-secs (+ (current-inexact-milliseconds) (* timeout-secs 1000))))
  (let loop ()
    (define open
      (for/list ([wv (in-list (all-webviews))]
                 #:unless (webview-closed? wv))
        wv))
    (cond
      [(null? open) #t]
      [(and deadline (>= (current-inexact-milliseconds) deadline)) #f]
      [else
       (sleep 0.05)
       (loop)])))

(module+ test
  (require rackunit)
  (check-true (retryable-webview-error? "CreateController failed: 0x80004004"))
  (check-true (retryable-webview-error? (exn:fail "CreateController failed: 0x80004004"
                                                  (current-continuation-marks))))
  (check-false (retryable-webview-error? (exn:fail "initialization timed out"
                                                   (current-continuation-marks))))
  (check-false (retryable-webview-error? #f))
  (define cache (box #f))
  (check-exn exn:fail?
             (lambda ()
               (cached-backend-table! cache
                                      (lambda ()
                                        (resolve-backend-table '(first second)
                                                               (lambda (name)
                                                                 (if (eq? name 'second)
                                                                     (error 'backend "missing export")
                                                                     void)))))))
  (check-false (unbox cache))
  (define table
    (cached-backend-table! cache (lambda () (resolve-backend-table '(first second) values))))
  (check-equal? (hash-ref table 'second) 'second)
  (check-eq? table (cached-backend-table! cache (lambda () (error 'backend "unexpected reload")))))
