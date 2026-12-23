#lang racket/base

;; Cross-platform WebView conformance suite (G4-S1). Exits 0 on success,
;; 1 on failure — designed for CI (runs on a real desktop session on all
;; three OSes; on Linux run under xvfb-run).
;;
;; Scenario coverage maps one-to-one onto the G4 conformance matrix
;; (docs/1.0-plan.md):
;;
;;   open, resource load   — HTTP window: open -> first page loads (title
;;                           commits) -> scheme/HTTP resources served
;;   capture               — composited page pixels in the PNG
;;   close                 — webview-close -> on-close -> closed? ->
;;                           window state persisted
;;   navigation policy     — the loopback HTTP adapter refuses foreign
;;                           Host headers (403) and serves loopback ones;
;;                           the native page runs on the controlled origin
;;   native transport      — open, controlled-origin load, hello, ping
;;                           round trip
;;   typed invoke          — typed route (GString param): valid invoke
;;                           returns the value, invalid invoke is rejected
;;                           with code invalid-args
;;   stream                — invokeStream delivers ordered chunks via
;;                           onDelta and the full text on the terminal
;;                           frame
;;   cancel                — an AbortSignal rejects the invoke at once and
;;                           closes the stream pipe server side (the
;;                           writer observes the close)
;;   events                — event-bus broadcasts arrive through
;;                           __glz1Events in broadcast order
;;   per-window denial     — a window opened with a restricted capability
;;                           gets capability-denied on a protected route
;;                           while the full-authority window passes
;;   deterministic teardown— shutdown! returns promptly, is idempotent,
;;                           and freezes the stats
;;   window icon           — Windows: the window class carries an icon (the
;;                           executable's), so the title bar, Alt-Tab and the
;;                           taskbar do not show the blank default
;;
;;   racket scripts/webview-e2e.rkt          (macOS / Windows)
;;   xvfb-run -a racket scripts/webview-e2e.rkt   (Linux)

(require racket/port
         racket/file
         racket/list
         racket/string
         racket/tcp
         ffi/unsafe
         ffi/unsafe/atomic
         glaze/api
         glaze/api-macros
         glaze/app
         glaze/capability
         glaze/events
         glaze/native-transport
         glaze/server
         (only-in glaze/types GString)
         (only-in glaze/tray/tray-protocol make-menu make-menu-item)
         glaze/webview/main)

;; stderr logging so the run leaves evidence in CI logs.
(define (log msg)
  (fprintf (current-error-port) "[e2e] ~a\n" msg))

(define failures '())
(define (check! name ok?)
  (printf "[e2e] ~a ~a\n" (if ok? "PASS" "FAIL") name)
  (unless ok?
    (set! failures (cons name failures))))

(define (wait-until pred [secs 30])
  (define deadline (+ (current-inexact-milliseconds) (* secs 1000)))
  (let loop ()
    (cond
      [(pred) #t]
      [(> (current-inexact-milliseconds) deadline) #f]
      [else
       (sleep 0.25)
       (loop)])))

;; Windows only. Every host executable carries an "APPLICATION" icon group —
;; Racket.exe's own, or the app's when built with --icon — so a GlazeWebView
;; window class whose icon is null is a regression, not an environment limit.
;; WM_GETICON alone would not do: it returns 0 until a window sets its own
;; icon, while the title bar falls back to the class icon, which is what is
;; inspected here (GCLP_HICON, GCLP_HICONSM).
(define (windows-window-class-has-icon? wv)
  (define GetClassLongPtrW
    (get-ffi-obj "GetClassLongPtrW" (ffi-lib "user32") (_fun _pointer _int -> _intptr)))
  (define hwnd
    ((dynamic-require 'glaze/webview/webview-windows 'win:webview-hwnd) (webview-handle wv)))
  (define big (and hwnd (GetClassLongPtrW hwnd -14)))
  (define small (and hwnd (GetClassLongPtrW hwnd -34)))
  (log (format "window class icons: big=0x~x small=0x~x" big small))
  (and (exact-positive-integer? big) (exact-positive-integer? small)))

;; ---- window: open, resource load, capture, close, navigation policy ----

(define dir (make-temporary-file "glaze-e2e-~a" 'directory))
(for ([page '("index.html" "p2.html")]
      [doc '(("<title>E2E loading</title>" "ONE") ("<title>E2E Two</title>" "TWO"))])
  (call-with-output-file
   (build-path dir page)
   (lambda (o)
     (if (string=? page "index.html")
         (fprintf
          o
          (string-append
           "<html><head>~a</head><body style=\"margin:0;background:#C15F3C\">"
           "<canvas id=\"paint\" width=\"600\" height=\"400\"></canvas><script>"
           "const c=document.getElementById('paint'),x=c.getContext('2d'),"
           "d=x.createImageData(c.width,c.height);let s=305419896;"
           "for(let i=0;i<d.data.length;i+=4){s^=s<<13;s^=s>>>17;s^=s<<5;"
           "d.data[i]=s&255;d.data[i+1]=(s>>>8)&255;d.data[i+2]=(s>>>16)&255;d.data[i+3]=255;}"
           "x.putImageData(d,0,0);document.title='E2E One';</script></body></html>")
          (first doc))
         (fprintf
          o
          "<html><head>~a</head><body style=\"background:#C15F3C;color:#fff\"><h1>~a</h1></body></html>"
          (first doc)
          (second doc))))
   #:exists 'replace))

;; Observe the actual page media query, not just the backend request registry.
(call-with-output-file
 (build-path dir "theme.html")
 (lambda (o)
   (display
    (string-append
     "<!doctype html><html><head><title>theme loading</title></head><body>"
     "<script>const m=matchMedia('(prefers-color-scheme: dark)');"
     "function report(){document.title=m.matches?'theme dark':'theme light';}"
     "m.addEventListener('change',report);report();</script></body></html>")
    o))
 #:exists 'replace)

(define capture-bus (make-event-bus))
(define-values (port stop) (start-server #:port 18970 #:public-dir dir #:events capture-bus))
(printf "[e2e] server up on ~a, backend-supported?=~a\n" port (webview-supported?))

(define closed? (box #f))
(define close-count 0)
(define close-atomic? #f)
(define close-native-destroyed? #f)
(define close-state-saved? #f)
(define state-path (make-temporary-file "glaze-window-state-e2e-~a.json"))
(define wv
  (open-window (format "http://127.0.0.1:~a/" port)
               #:title "glaze e2e"
               #:width 640
               #:height 480
               #:window-state state-path
               #:on-close (lambda ()
                            (set! close-count (add1 close-count))
                            (set! close-atomic? (in-atomic-mode?))
                            (when (eq? (system-type 'os) 'windows)
                              (define native-hwnd
                                (dynamic-require 'glaze/webview/webview-windows 'win:webview-hwnd))
                              (set! close-native-destroyed? (not (native-hwnd (webview-handle wv))))
                              (set! close-state-saved? (window-state? (read-window-state state-path))))
                            (set-box! closed? #t))))
(check! "open: open-window returns webview" (webview? wv))
(unless (webview? wv)
  (printf "[e2e] backend unavailable on this host — FAIL\n")
  (exit 1))

(define title1-ok? (wait-until (lambda () (equal? (webview-title wv) "E2E One"))))
(unless title1-ok?
  (log (format "timeout: title=~s url=~s" (webview-title wv) (webview-url wv))))
(check! "resource load: page 1 title commits" title1-ok?)
(check! "resource load: page 1 url" (equal? (webview-url wv) (format "http://127.0.0.1:~a/" port)))
(when (eq? (system-type 'os) 'windows)
  (check! "window icon: window class carries the executable's icon"
          (windows-window-class-has-icon? wv)))

;; Windows menu commands must dispatch only to the installed callback table.
(when (eq? (system-type 'os) 'windows)
  (define user32 (ffi-lib "user32"))
  (define SendMessageW
    (get-ffi-obj "SendMessageW" user32 (_fun _pointer _uint _uintptr _intptr -> _intptr)))
  (define hwnd
    ((dynamic-require 'glaze/webview/webview-windows 'win:webview-hwnd) (webview-handle wv)))
  (define old-count 0)
  (define new-count 0)
  (define (send-menu! id [notification 0])
    (SendMessageW hwnd #x0111 (bitwise-ior id (arithmetic-shift notification 16)) 0))
  (webview-set-menu!
   wv (list (make-menu "Old" (list (make-menu-item "Action" #:action (lambda () (set! old-count (add1 old-count))))))))
  (send-menu! 1)
  (check! "menu: installed callback dispatches" (= old-count 1))
  (webview-set-menu!
   wv (list (make-menu "New" (list (make-menu-item "Action" #:action (lambda () (set! new-count (add1 new-count))))))))
  (send-menu! 1)
  (check! "menu: replacement dispatches new callback only" (and (= old-count 1) (= new-count 1)))
  (send-menu! 1 1)
  (check! "menu: non-menu notification ignored" (= new-count 1))
  ;; Fail after building one valid submenu: the previous installed menu
  ;; must survive, rather than dispatching a partially built replacement.
  (define rejected?
    (with-handlers ([exn:fail? (lambda (_) #t)])
      (webview-set-menu!
       wv (list (make-menu "Partial" (list (make-menu-item "Action"))) 'invalid-menu))
      #f))
  (check! "menu: invalid replacement rejected" rejected?)
  (send-menu! 1)
  (check! "menu: failed replacement preserves previous callback" (= new-count 2))
  (define other
    (open-window (format "http://127.0.0.1:~a/p2.html" port)
                 #:title "glaze menu isolation"
                 #:width 400
                 #:height 300))
  (if (not (webview? other))
      (check! "menu: second window opens" #f)
      (dynamic-wind
       void
       (lambda ()
         (define other-count 0)
         (define other-hwnd
           ((dynamic-require 'glaze/webview/webview-windows 'win:webview-hwnd)
            (webview-handle other)))
         (webview-set-menu!
          other (list (make-menu "Other"
                                 (list (make-menu-item "Action"
                                                       #:action (lambda () (set! other-count (add1 other-count))))))))
         (SendMessageW other-hwnd #x0111 1 0)
         (check! "menu: second window dispatches its own ID 1" (and (= other-count 1) (= new-count 2)))
         (send-menu! 1)
         (check! "menu: first window retains independent ID 1" (and (= other-count 1) (= new-count 3)))
         (webview-set-menu! other '())
         (SendMessageW other-hwnd #x0111 1 0)
         (send-menu! 1)
         (check! "menu: second window removal leaves first intact" (and (= other-count 1) (= new-count 4))))
       (lambda () (webview-close other))))
  (define before-removal new-count)
  (webview-set-menu! wv '())
  (send-menu! 1)
  (check! "menu: removed callback no longer dispatches" (= new-count before-removal)))

;; Windows resource soak, enabled in the Windows E2E job.
;; For local runs set GLAZE_WINDOWS_MENU_SOAK=1 on a quiet desktop.
;; IsMenu checks detached native handles directly; GetGuiResources samples
;; process-wide USER objects, not private bytes or the WebView2 child heap.
(when (and (eq? (system-type 'os) 'windows)
           (equal? (getenv "GLAZE_WINDOWS_MENU_SOAK") "1"))
  (define user32 (ffi-lib "user32"))
  (define kernel32 (ffi-lib "kernel32"))
  (define GetMenu (get-ffi-obj "GetMenu" user32 (_fun _pointer -> _pointer)))
  (define IsMenu (get-ffi-obj "IsMenu" user32 (_fun _pointer -> _bool)))
  (define GetCurrentProcess
    (get-ffi-obj "GetCurrentProcess" kernel32 (_fun -> _pointer)))
  (define GetGuiResources
    (get-ffi-obj "GetGuiResources" user32 (_fun _pointer _uint -> _uint)))
  (define hwnd
    ((dynamic-require 'glaze/webview/webview-windows 'win:webview-hwnd)
     (webview-handle wv)))
  (define process (GetCurrentProcess))
  (define (user-objects) (GetGuiResources process 1)) ; GR_USEROBJECTS
  (define (install-menu! n)
    (webview-set-menu!
     wv
     (list (make-menu (format "Soak ~a" n)
                      (list (make-menu-item "One")
                            (make-menu-item "Two")
                            (make-menu-item "Three"))))))
  (dynamic-wind
   void
   (lambda ()
     ;; Warm up native menu machinery before taking the baseline.
     (for ([i (in-range 10)]) (install-menu! i))
     (define before (user-objects))
     (define peak before)
     (define detached-ok? #t)
     (define samples-ok? (positive? before))
     (define rollback-ok? #t)
     (define (sample!)
       (define count (user-objects))
       (unless (positive? count)
         (set! samples-ok? #f))
       (set! peak (max peak count)))
     (for ([i (in-range 200)])
       (define previous (GetMenu hwnd))
       (install-menu! i)
       (define current (GetMenu hwnd))
       (unless (and previous current (IsMenu current) (not (IsMenu previous)))
         (set! detached-ok? #f))
       (sample!)
       ;; Exercise failure after a native submenu has been allocated.
       ;; The installed menu must survive and the failed construction
       ;; must not leave its temporary USER objects behind.
       (when (zero? (modulo i 5))
         (define rejected?
           (with-handlers ([exn:fail? (lambda (_) #t)])
             (webview-set-menu!
              wv (list (make-menu "Partial" (list (make-menu-item "Action"))) 'invalid-menu))
             #f))
         (define retained (GetMenu hwnd))
         (unless (and rejected? retained current
                      (= (cast retained _pointer _uintptr)
                         (cast current _pointer _uintptr))
                      (IsMenu retained))
           (set! rollback-ok? #f))
         (sample!)))
     (define after (user-objects))
     (log (format "menu soak: USER objects baseline=~a peak=~a final=~a"
                  before peak after))
     (check! "menu soak: 200 detached handles destroyed" detached-ok?)
     (check! "menu soak: 40 failed replacements retain installed handle" rollback-ok?)
     (check! "menu soak: USER object sampling available" (and samples-ok? (positive? after)))
     ;; Process-wide noise can add a few unrelated USER objects; this is
     ;; a bounded-growth gate rather than an exact per-menu object count.
     (check! "menu soak: bounded USER object growth"
             (and samples-ok? (positive? after) (<= (- peak before) 16) (<= (- after before) 8))))
   (lambda () (webview-set-menu! wv '()))))

;; Exercise the appearance request contract independently of page styling.
(check! "appearance: defaults to system" (eq? (webview-appearance wv) 'system))
(when (eq? (system-type 'os) 'macosx)
  (for ([mode (in-list '(dark light system))])
    (check! (format "appearance: macOS accepts ~a" mode) (webview-set-appearance! wv mode))
    (check! (format "appearance: macOS records ~a" mode) (eq? (webview-appearance wv) mode))))
(when (eq? (system-type 'os) 'windows)
  ;; Windows runners may lack Windows 11 caption attributes or use high
  ;; contrast. In either case failure must preserve the recorded request.
  (for ([mode (in-list '(dark light system))])
    (define before (webview-appearance wv))
    (define accepted? (webview-set-appearance! wv mode))
    (log (format "appearance: Windows ~a accepted=~s" mode accepted?))
    (check! (format "appearance: Windows ~a request state" mode)
            (eq? (webview-appearance wv) (if accepted? mode before)))
    (when (and accepted? (eq? mode 'dark))
      ;; DWMWA_CAPTION_COLOR and DWMWA_TEXT_COLOR are documented setters,
      ;; not getters. Native visual acceptance remains a separate gate.
      (log "appearance: dark caption setter accepted; visual result not verified")))
  (check! "appearance: Windows system restoration" (eq? (webview-appearance wv) 'system)))
(when (eq? (system-type 'os) 'unix)
  (check! "appearance: unsupported GTK override rejected" (not (webview-set-appearance! wv 'dark)))
  (check! "appearance: GTK request remains system" (eq? (webview-appearance wv) 'system)))

(define geometry-ready? (wait-until (lambda () (webview-window-state wv)) 10))
(check! "window geometry is observable" geometry-ready?)
(check! "virtual desktop is observable" (screen-area? (webview-screen-area)))
(when geometry-ready?
  (define current (webview-window-state wv))
  (webview-set-window-state!
   wv
   (window-state (window-state-x current) (window-state-y current) 620 460 #f))
  (check! "window geometry is mutable"
          (wait-until (lambda ()
                        (define changed (webview-window-state wv))
                        (and changed
                             (>= (window-state-width changed) 600)
                             (>= (window-state-height changed) 440)))
                      10)))

;; The first page paints deterministic high-entropy pixels into a canvas. A
;; title can commit while macOS still shows a white, uncomposited remote layer;
;; requiring a large PNG makes that failure visible to CI.
(define shot
  (let retry ([deadline (+ (current-inexact-milliseconds) 10000)])
    (define s (and (webview? wv) (webview-capture! wv)))
    (cond
      [(and s (file-exists? s) (>= (file-size s) 50000)) s]
      [(> (current-inexact-milliseconds) deadline) #f]
      [else
       (sleep 0.3)
       (retry deadline)])))
(check! "capture: composited page pixels" (and shot #t))
(when shot
  (log (format "capture: ~a (~a bytes)" shot (file-size shot))))

;; Keep a real HTTP SSE response writer alive while taking a capture.
(when (eq? (system-type 'os) 'unix)
  (define-values (sse-in sse-out) (tcp-connect "127.0.0.1" port))
  (dynamic-wind
   void
   (lambda ()
     (fprintf sse-out "GET /glaze/events HTTP/1.1\r\nHost: 127.0.0.1:~a\r\nConnection: keep-alive\r\n\r\n" port)
     (flush-output sse-out)
     (define status (sync/timeout 10 (read-line-evt sse-in 'any)))
     (check! "capture SSE: stream connected" (and (string? status) (string-contains? status "200")))
     (when (and (string? status) (string-contains? status "200"))
       (sleep 1)
       (define capture (webview-capture! wv))
       (check! "capture SSE: screenshot while stream open" (and capture (file-exists? capture)))
       (when (and capture (file-exists? capture)) (delete-file capture))
       (bus-broadcast! capture-bus 'capture-probe "alive")
       (define received?
         (let loop ([deadline (+ (current-inexact-milliseconds) 10000)])
           (define remaining (/ (- deadline (current-inexact-milliseconds)) 1000.0))
           (and (positive? remaining)
                (let ([line (sync/timeout remaining (read-line-evt sse-in 'any))])
                  (and (string? line)
                       (or (string-contains? line "capture-probe") (loop deadline)))))))
       (check! "capture SSE: writer remains alive after screenshot" received?)))
   (lambda ()
     (close-input-port sse-in)
     (close-output-port sse-out))))

(webview-navigate wv (format "http://127.0.0.1:~a/p2.html" port))
(define title2-ok? (wait-until (lambda () (equal? (webview-title wv) "E2E Two"))))
(unless title2-ok?
  (log (format "nav timeout: title=~s url=~s" (webview-title wv) (webview-url wv))))
(check! "navigate: page 2 title commits" title2-ok?)

;; Exercise borrowed UTF-16 Navigate inputs repeatedly, after the native
;; call has returned. This verifies functionality, not heap consumption.
(when (eq? (system-type 'os) 'windows)
  (for ([i (in-range 6)])
    (define first? (even? i))
    (define page (if first? "index.html" "p2.html"))
    (define expected (if first? "E2E One" "E2E Two"))
    (webview-navigate wv (format "http://127.0.0.1:~a/~a?iteration=~a" port page i))
    (check! (format "navigate: repeated Windows navigation ~a" i)
            (wait-until (lambda () (equal? (webview-title wv) expected))))))

;; All platforms must expose a page-level scheme. macOS explicitly supports
;; per-window appearance, so require its media query to follow live changes.
;; Other backends currently promise only the native request contract.
(webview-navigate wv (format "http://127.0.0.1:~a/theme.html" port))
(define (page-scheme-ready?)
  (and (member (webview-title wv) '("theme dark" "theme light")) #t))
(check! "appearance: page media query observable" (wait-until page-scheme-ready?))
(define original-page-theme (webview-title wv))
(log (format "appearance: system page media query ~s" original-page-theme))
(when (eq? (system-type 'os) 'macosx)
  (for ([mode (in-list '(dark light))])
    (check! (format "appearance: page override ~a accepted" mode)
            (webview-set-appearance! wv mode))
    (check! (format "appearance: page media query follows ~a" mode)
            (wait-until (lambda () (equal? (webview-title wv) (format "theme ~a" mode))) 10)))
  (check! "appearance: restore page system request" (webview-set-appearance! wv 'system))
  (check! "appearance: page media query restores system"
          (wait-until (lambda () (equal? (webview-title wv) original-page-theme)) 10)))

;; Explicit appearance must remain scoped to a window. Check the second
;; window while changing the first; on Windows the native contract alone
;; is currently supported, so do not claim WebView2 media-query parity.
(when (eq? (system-type 'os) 'macosx)
  (define other
    (open-window (format "http://127.0.0.1:~a/theme.html" port)
                 #:title "glaze appearance isolation"
                 #:width 400
                 #:height 300
                 #:appearance 'light))
  (dynamic-wind
   void
   (lambda ()
     (check! "appearance: second window initially light"
             (wait-until (lambda () (equal? (webview-title other) "theme light")) 10))
     (check! "appearance: first window accepts dark"
             (webview-set-appearance! wv 'dark))
     (check! "appearance: first window becomes dark"
             (wait-until (lambda () (equal? (webview-title wv) "theme dark")) 10))
     (check! "appearance: second window remains light"
             (and (eq? (webview-appearance other) 'light)
                  (equal? (webview-title other) "theme light")))
     (check! "appearance: second window accepts dark"
             (webview-set-appearance! other 'dark))
     (check! "appearance: second window becomes dark"
             (wait-until (lambda () (equal? (webview-title other) "theme dark")) 10))
     (check! "appearance: first window accepts light"
             (webview-set-appearance! wv 'light))
     (check! "appearance: first window becomes light"
             (wait-until (lambda () (equal? (webview-title wv) "theme light")) 10))
     (check! "appearance: second window remains dark"
             (and (eq? (webview-appearance other) 'dark)
                  (equal? (webview-title other) "theme dark"))))
   (lambda ()
     (webview-close other)
     (webview-set-appearance! wv 'system))))

;; Navigation/serving policy: the loopback HTTP adapter refuses foreign
;; Host headers and serves loopback ones. Probed with raw TCP so the
;; check observes exactly what a WebView navigation would hit.
(define (probe-host-status host)
  (define-values (in out) (tcp-connect "127.0.0.1" port))
  (fprintf out "GET / HTTP/1.1\r\nHost: ~a\r\nConnection: close\r\n\r\n" host)
  (flush-output out)
  (define line (read-line in 'return-linefeed))
  (close-input-port in)
  (close-output-port out)
  (and (string? line)
       (let ([m (regexp-match #px"^HTTP/1\\.[01] ([0-9]{3})" line)])
         (and m (string->number (second m))))))
(define foreign-status (probe-host-status "evil.example"))
(define loopback-status (probe-host-status (format "127.0.0.1:~a" port)))
(log (format "host probes: foreign=~s loopback=~s" foreign-status loopback-status))
(check! "navigation policy: foreign Host refused" (equal? foreign-status 403))
(check! "navigation policy: loopback Host served" (equal? loopback-status 200))

(cond
  [(eq? (system-type 'os) 'windows)
   (define SendMessageW
     (get-ffi-obj "SendMessageW" (ffi-lib "user32") (_fun _pointer _uint _uintptr _intptr -> _intptr)))
   (define hwnd
     ((dynamic-require 'glaze/webview/webview-windows 'win:webview-hwnd) (webview-handle wv)))
   ;; Both requests are delivered on a native callback stack. The pump
   ;; must own the eventual close, invoking the application only once.
   (SendMessageW hwnd #x0010 0 0)
   (SendMessageW hwnd #x0010 0 0)
   (check! "close: Windows WM_CLOSE reaches deferred teardown"
           (wait-until (lambda () (and (unbox closed?) (webview-closed? wv)))))
   (check! "close: Windows on-close runs outside atomic mode" (not close-atomic?))
   (check! "close: Windows repeated WM_CLOSE fires callback once" (= close-count 1))
   (check! "close: Windows notification follows native HWND destruction" close-native-destroyed?)
   (check! "close: Windows geometry saved before application notification" close-state-saved?)]
  [else (webview-close wv)])
(sleep 0.5)
(check! "close: on-close fired" (unbox closed?))
(check! "appearance: closed window reports closed" (webview-closed? wv))
(let ([before (webview-appearance wv)])
  (check! "appearance: closed window rejects change" (not (webview-set-appearance! wv 'dark)))
  (check! "appearance: closed window retains request" (eq? (webview-appearance wv) before)))
(check! "close: window state persisted" (window-state? (read-window-state state-path)))

(stop)
(delete-directory/files dir)
(when (file-exists? state-path)
  (delete-file state-path))

;; ---- native transport conformance: hello, typed invoke, stream, cancel,
;; ---- events, deterministic teardown ----
;; The page loads from glaze://app/ (never a TCP port) and runs the full
;; invoke battery through the host's message handler, reporting every step
;; back through api/conf-done. This proves the FULL loop per scenario:
;; bootstrap injected at document start, message reached the transport,
;; dispatch ran the route, and the response was delivered back into the
;; page's promise chain.
(define nt-dir (make-temporary-file "glaze-e2e-native-~a" 'directory))
(define nt-page
  (string-append
   "<!DOCTYPE html><html><head><title>native-e2e</title>"
   "<script src=\"/glaze/api.js\"></script></head><body>native</body>"
   "<script>"
   "var results = {};"
   "function rec(name, ok, detail) {"
   "  results[name] = { ok: ok === true, detail: detail === undefined ? null : detail };"
   "}"
   "var got = [];"
   "glaze.on('conf-evt', function (data) { got.push(data && data.n); });"
   "var chain = Promise.resolve();"
   "chain = chain.then(function () {"
   "  return glaze.hello().then(function (h) {"
   "    rec('hello', h && h.glz === 1 && Array.isArray(h.routes)"
   "      && h.routes.some(function (r) { return r.path === '/api/ping'; }));"
   "  });"
   "});"
   "chain = chain.then(function () {"
   "  return glaze.invoke('api/ping').then(function (v) { rec('ping', v && v.pong === true); });"
   "});"
   "chain = chain.then(function () {"
   "  return glaze.invoke('api/typed-echo', { word: 'ok' })"
   "    .then(function (v) { rec('typed-ok', v && v.word === 'ok'); });"
   "});"
   "chain = chain.then(function () {"
   "  var word = '中文 café ' + String.fromCodePoint(0x1F680, 0x2000B);"
   "  return glaze.invoke('api/typed-echo', { word: word })"
   "    .then(function (v) { rec('unicode', v && v.word === word); });"
   "});"
   "chain = chain.then(function () {"
   "  return glaze.invoke('api/typed-echo', { word: 123 })"
   "    .then(function () { rec('typed-bad', false, 'resolved'); },"
   "          function (e) { rec('typed-bad', e && e.code === 'invalid-args', e && e.code); });"
   "});"
   "chain = chain.then(function () {"
   "  var batch = [];"
   "  for (var i = 0; i < 24; i++) {"
   "    batch.push(glaze.invoke('api/typed-echo', { word: 'burst-' + i }));"
   "  }"
   "  return Promise.all(batch).then(function (values) {"
   "    rec('burst', values.length === 24 && values.every(function (v, i) {"
   "      return v && v.word === 'burst-' + i;"
   "    }));"
   "  });"
   "});"
   "chain = chain.then(function () {"
   "  var deltas = [];"
   "  return glaze.invokeStream('api/stream', {},"
   "    { onDelta: function (t) { deltas.push(t); } })"
   "    .then(function (full) {"
   "      rec('stream', full === 'alpha-beta-gamma-' && deltas.length === 3,"
   "          deltas.join('|'));"
   "    });"
   "});"
   "chain = chain.then(function () {"
   "  var ctrl = new AbortController();"
   "  var p = glaze.invokeStream('api/slow', {}, { signal: ctrl.signal });"
   "  setTimeout(function () { ctrl.abort(); }, 400);"
   "  return p.then(function () { rec('cancel', false, 'resolved'); },"
   "                function (e) {"
   "                  rec('cancel', String(e).indexOf('aborted') >= 0, String(e));"
   "                });"
   "});"
   "chain = chain.then(function () {"
   "  return glaze.invoke('api/conf-ready').then(function () {"
   "    return new Promise(function (resolve) {"
   "      var tries = 0;"
   "      var iv = setInterval(function () {"
   "        tries++;"
   "        if (got.length >= 3 || tries > 100) {"
   "          clearInterval(iv);"
   "          rec('events', got.join(',') === '1,2,3', got.join(','));"
   "          resolve();"
   "        }"
   "      }, 100);"
   "    });"
   "  });"
   "});"
   "chain = chain.then(function () {"
   "  results.href = location.href;"
   "  return glaze.invoke('api/conf-done', results);"
   "});"
   "chain.catch(function (e) { window.__confError = String(e); });"
   "</script></html>"))
(call-with-output-file (build-path nt-dir "index.html")
                       (lambda (o) (display nt-page o))
                       #:exists 'replace)

(define conf-results (box #f))
(define conf-sema (make-semaphore 0))
(define slow-canceled (box #f))
(define conf-bus (make-event-bus))

(define-api-routes conf-typed
                   [(POST "api/typed-echo") (typed-echo [word GString]) (hasheq 'word word)])

(define nt-routes
  (append conf-typed
          (list (GET "api/ping" (lambda (_req) (hasheq 'pong #t)))
                (GET "api/stream"
                     (lambda (_req)
                       (streaming-response (lambda (out)
                                             (for ([chunk (in-list '("alpha-" "beta-" "gamma-"))])
                                               (sleep 0.05)
                                               (display chunk out)
                                               (flush-output out))))))
                (GET "api/slow"
                     (lambda (_req)
                       (streaming-response
                        (lambda (out)
                          (let loop ([i 0])
                            (when (< i 100)
                              ;; The transport signals cancel by breaking the writer and
                              ;; closing the stream pipe; both surfaces are observable.
                              (with-handlers ([exn:break? (lambda (_e) (set-box! slow-canceled #t))]
                                              [exn:fail? (lambda (_e) (set-box! slow-canceled #t))])
                                (display (format "tick-~a;" i) out)
                                (flush-output out)
                                (sleep 0.05)
                                (loop (add1 i)))))))))
                (POST "api/conf-ready"
                      (lambda (_req)
                        (thread (lambda ()
                                  (for ([n (in-list '(1 2 3))])
                                    (sleep 0.1)
                                    (bus-broadcast! conf-bus 'conf-evt (hasheq 'n n)))))
                        (hasheq 'ready #t)))
                (POST "api/conf-done"
                      (lambda (req)
                        (set-box! conf-results (request-json-body req))
                        (semaphore-post conf-sema)
                        (hasheq 'saved #t))))))

(define nt (start-native-transport #:api nt-routes #:events conf-bus #:public-dir nt-dir))
(define nt-closed? (box #f))
(define windows-handler-count
  (and (eq? (system-type 'os) 'windows)
       (dynamic-require 'glaze/webview/webview-windows 'win:live-event-handler-count)))
(define handlers-before (and windows-handler-count (windows-handler-count)))
(define windows-completion-count
  (and (eq? (system-type 'os) 'windows)
       (dynamic-require 'glaze/webview/webview-windows 'win:live-completion-handler-count)))
(define windows-options-count
  (and (eq? (system-type 'os) 'windows)
       (dynamic-require 'glaze/webview/webview-windows 'win:live-options-count)))
(define windows-apartment-activity-count
  (and (eq? (system-type 'os) 'windows)
       (dynamic-require 'glaze/webview/webview-windows 'win:apartment-activity-count)))
(when windows-completion-count
  (check! "open: earlier Windows creation handlers retired"
          (zero? (windows-completion-count))))
(define options-before (and windows-options-count (windows-options-count)))
(define ntw
  (open-webview (native-app-origin)
                #:title "glaze e2e native"
                #:width 640
                #:height 480
                #:native-transport nt
                #:on-close (lambda () (set-box! nt-closed? #t))))
(check! "open: native window opens" (webview? ntw))
(when windows-handler-count
  (check! "open: native bridge owns two event handlers"
          (= (windows-handler-count) (+ handlers-before 2))))
(define nt-url-ok?
  (wait-until (lambda ()
                (and (webview-url ntw) (string-prefix? (webview-url ntw) (native-app-origin))))))
(check! "resource load: native page committed from the controlled origin" nt-url-ok?)

(define conf-done? (wait-until (lambda () (semaphore-try-wait? conf-sema)) 60))
(unless conf-done?
  (log (format "conf timeout: stats=~s error~s"
               (native-transport-stats nt)
               (and (webview? ntw) (webview-last-error)))))
(check! "hello: GLZ1 hello reports the command surface" (and conf-done? #t))
(define results (unbox conf-results))
(for ([step (in-list '(hello ping typed-ok unicode typed-bad burst stream cancel events))])
  (define r (and (hash? results) (hash-ref results step #f)))
  (check! (format "~a: page reports pass" step) (and (hash? r) (equal? (hash-ref r 'ok #f) #t)))
  (define detail (and (hash? r) (hash-ref r 'detail #f)))
  (when (and detail (not (equal? detail "invalid-args")))
    (log (format "~a detail: ~s" step detail))))
(check! "typed invoke: invalid param rejected with invalid-args"
        (equal? (and (hash? results) (hash-ref (hash-ref results 'typed-bad #f) 'detail #f))
                "invalid-args"))
(check! "cancel: backend writer observed the stream pipe close"
        (wait-until (lambda () (unbox slow-canceled)) 10))
(check! "events: three broadcasts delivered in order"
        (equal? (and (hash? results) (hash-ref (hash-ref results 'events #f) 'detail #f)) "1,2,3"))
(check! "navigation policy: native page really runs on the controlled origin"
        (string-prefix? (or (and (hash? results) (hash-ref results 'href #f)) "")
                        (native-app-origin)))

(define nt-stats (native-transport-stats nt))
(log (format "native stats: ~s" nt-stats))
(check! "resource load: scheme served the page resources"
        (>= (hash-ref nt-stats 'resources-served 0) 1))
(check! "native transport: message handler carried the battery"
        (>= (hash-ref nt-stats 'messages-received 0) 6))

;; Deterministic teardown: close, then shut the transport down twice —
;; both calls must return promptly (no hang) and the stats must freeze.
(webview-close ntw)
(sleep 0.5)
(check! "close: native window on-close fired" (unbox nt-closed?))
(check! "close: closed? reports closed" (webview-closed? ntw))
(check! "close: title unavailable" (not (webview-title ntw)))
(check! "close: URL unavailable" (not (webview-url ntw)))
(check! "close: capture unavailable" (not (webview-capture! ntw)))
(check! "close: geometry unavailable" (not (webview-window-state ntw)))
(when (eq? (system-type 'os) 'windows)
  ;; Keep the transport alive during close; late WebView2 callbacks must
  ;; not retain a usable interface or require a second Release.
  (webview-close ntw)
  (check! "close: repeated Windows native close is safe" (webview-closed? ntw))
  (check! "close: repeated Windows close leaves title unavailable" (not (webview-title ntw)))
  (check! "close: repeated Windows close leaves URL unavailable" (not (webview-url ntw)))
  (check! "close: native event handler count returns to baseline"
          (wait-until (lambda () (= (windows-handler-count) handlers-before)) 5))
  (check! "close: Windows creation handlers retired"
          (wait-until (lambda () (zero? (windows-completion-count))) 5))
  ;; The runtime may keep an options reference for its environment.
  ;; Compare against the baseline after native close, not immediately
  ;; after the asynchronous creation request has returned.
  (check! "close: Windows options count returns to baseline"
          (wait-until (lambda () (<= (windows-options-count) options-before)) 10)))
(define sd1-thread (thread (lambda () (native-transport-shutdown! nt))))
(check! "teardown: shutdown returns promptly" (sync/timeout 10 sd1-thread))
(define stats-after-shutdown (native-transport-stats nt))
(define sd2-thread (thread (lambda () (native-transport-shutdown! nt))))
(check! "teardown: repeated shutdown is idempotent" (sync/timeout 5 sd2-thread))
(check! "teardown: stats frozen after shutdown"
        (equal? (native-transport-stats nt) stats-after-shutdown))

;; ---- Linux final-close regression qualification (#249) ----
;; Exercise real GTK windows with independent native transports. Unlike the
;; single-window conformance case, keep a main window alive while opening and
;; closing multiple captured popups, then close the main window directly.
(when (eq? (system-type 'os) 'unix)
  (define close-dir (make-temporary-file "glaze-close-e2e-~a" 'directory))
  (dynamic-wind
   void
   (lambda ()
     (call-with-output-file
      (build-path close-dir "index.html")
      (lambda (out)
        (display
         (string-append
          "<!DOCTYPE html><html><head><title>loading</title>"
          "<script src='/glaze/api.js'></script></head><body>close probe"
          "<script>glaze.invoke('api/ping').then(function () {"
          "document.title='close probe ready';"
          "});</script></body></html>")
         out)))
     (define routes (list (GET "api/ping" (lambda (_req) (hasheq 'pong #t)))))
     (define (with-probe label body)
       (define transport (start-native-transport #:api routes #:public-dir close-dir))
       (define closes (box 0))
       (dynamic-wind
        void
        (lambda ()
          (define window
            (open-webview (native-app-origin)
                          #:title label
                          #:width 480
                          #:height 320
                          #:native-transport transport
                          #:on-close (lambda () (set-box! closes (add1 (unbox closes))))))
          (dynamic-wind
           void
           (lambda ()
             (check! (format "~a: bridge round trip" label)
                     (wait-until (lambda () (equal? (webview-title window) "close probe ready")) 30))
             (body window))
           (lambda ()
             (log (format "linux close probe: closing ~a" label))
             (webview-close window)
             (check! (format "~a: closed" label)
                     (wait-until (lambda () (webview-closed? window)) 5))
             (check! (format "~a: callback exactly once" label) (= (unbox closes) 1))
             (webview-close window)
             (check! (format "~a: repeated close does not notify" label) (= (unbox closes) 1)))))
        (lambda ()
          (define shutdown (thread (lambda () (native-transport-shutdown! transport))))
          (check! (format "~a: transport shutdown" label) (sync/timeout 10 shutdown)))))
     (define (capture-probe label window)
       (define shot (webview-capture! window))
       (check! (format "~a: capture" label) (and shot (file-exists? shot)))
       (when (and shot (file-exists? shot))
         (delete-file shot)))
     (with-probe
      "linux main"
      (lambda (main)
        (for ([i (in-range 3)])
          (define label (format "linux popup ~a" i))
          (with-probe label (lambda (popup) (capture-probe label popup)))
          (check! "linux main: survives popup close" (not (webview-closed? main))))
        (capture-probe "linux main after popups" main))))
   (lambda () (delete-directory/files close-dir))))

;; ---- per-window denial ----
;; Every window is its own identity: run-app carries the full authority,
;; but a second window opened with #:capability gets its own transport
;; carrying only that authority. Its page invokes a protected route,
;; catches the typed denial, and reports the code through an allowed
;; route — proving grants attach to the window, not a shared origin.
(define pw-dir (make-temporary-file "glaze-e2e-pw-~a" 'directory))
(define (pw-page invoke-js)
  (string-append "<!DOCTYPE html><html><head><title>pw</title>"
                 "<script src=\"/glaze/api.js\"></script></head><body>pw</body>"
                 "<script>"
                 invoke-js
                 "</script></html>"))
(call-with-output-file
 (build-path pw-dir "index.html")
 (lambda (o)
   (display
    (pw-page
     "glaze.invoke('api/ping').then(function () { return glaze.invoke('api/open-second-window'); })")
    o)))
(call-with-output-file
 (build-path pw-dir "restricted.html")
 (lambda (o)
   (display
    (pw-page
     "glaze.invoke('api/secret').catch(function (e) { return glaze.invoke('api/report-denied', { code: e.code }); })")
    o)))
(define pw-denied (box #f))
(define pw-sema (make-semaphore 0))
(define pw-routes
  (list (GET "api/ping" #:permission 'ping:read (lambda (_req) (hasheq 'pong #t)))
        (GET "api/secret" #:permission 'secret:read (lambda (_req) (hasheq 'classified #t)))
        (POST "api/report-denied"
              #:permission 'report:write
              (lambda (req)
                (set-box! pw-denied (request-json-body req))
                (semaphore-post pw-sema)
                (hasheq 'saved #t)))
        (POST "api/open-second-window"
              #:permission 'window:open
              (lambda (_req)
                (open-app-window "glaze://app/restricted.html"
                                 #:title "restricted"
                                 #:capability (make-capability "pw-limited" '(report:write)))
                (hasheq 'opened #t)))))
(define pw-thread
  (thread (lambda ()
            (with-handlers ([exn:fail? (lambda (e)
                                         (fprintf (current-error-port)
                                                  "[e2e] pw run-app exn: ~a\n"
                                                  (exn-message e)))])
              (run-app #:public-dir pw-dir
                       #:api pw-routes
                       #:transport 'native
                       #:api-token #f
                       #:capability (make-capability "pw-full" '(secret:read ping:read window:open report:write))
                       #:title "per-window"
                       #:on-ready (lambda (_wv _u)
                                    (thread (lambda ()
                                              (sync/timeout 30 pw-sema)
                                              (sleep 0.5)
                                              (app-quit!)))))))))
(check! "per-window denial: app completed" (sync/timeout 60 (thread-dead-evt pw-thread)))
(check! "per-window denial: restricted window invoke denied"
        (equal? (and (hash? (unbox pw-denied)) (hash-ref (unbox pw-denied) 'code))
                "capability-denied"))
(delete-directory/files pw-dir)

;; ---- Windows native lifecycle: overlapping windows and reopen ----
;; Independent transports keep each window's bridge and resource handlers
;; distinct. Close one while the other is live, then reopen a fresh pair.
(when (eq? (system-type 'os) 'windows)
  (define lifecycle-dir (make-temporary-file "glaze-win-lifecycle-~a" 'directory))
  (define baseline (windows-handler-count))
  (define options-baseline (windows-options-count))
  (define activity-baseline (windows-apartment-activity-count))
  (define (with-native-window proc)
    (define transport (start-native-transport #:api '() #:public-dir lifecycle-dir))
    (dynamic-wind
     void
     (lambda ()
       (define w (open-webview (native-app-origin)
                               #:title "Windows lifecycle"
                               #:width 400
                               #:height 300
                               #:native-transport transport))
       (dynamic-wind void (lambda () (proc w)) (lambda () (webview-close w))))
     (lambda () (native-transport-shutdown! transport))))
  (dynamic-wind
   void
   (lambda ()
     (call-with-output-file
      (build-path lifecycle-dir "index.html")
      (lambda (o) (display "<!doctype html><title>Lifecycle ready</title>" o)))
     (for ([cycle (in-range 2)])
       (with-native-window
        (lambda (first)
          (with-native-window
           (lambda (second)
             (check! "lifecycle: both windows loaded"
                     (wait-until (lambda ()
                                   (and (equal? (webview-title first) "Lifecycle ready")
                                        (equal? (webview-title second) "Lifecycle ready")))
                                 30))
             (check! "lifecycle: two windows own four event handlers"
                     (= (windows-handler-count) (+ baseline 4)))
             (check! "lifecycle: apartment holds both windows and four event handlers"
                     (>= (windows-apartment-activity-count) (+ activity-baseline 6)))
             (define closing (if (zero? cycle) first second))
             (define surviving (if (zero? cycle) second first))
             (webview-close closing)
             (check! "lifecycle: closing one window releases only its handlers"
                     (wait-until (lambda () (= (windows-handler-count) (+ baseline 2))) 5))
             (check! "lifecycle: surviving native window remains usable"
                     (and (not (webview-closed? surviving))
                          (equal? (webview-title surviving) "Lifecycle ready")))))))
       (check! "lifecycle: event handlers return to baseline after pair closes"
               (wait-until (lambda () (= (windows-handler-count) baseline)) 5))
       (check! "lifecycle: completion handlers retire after reopen"
               (wait-until (lambda () (zero? (windows-completion-count))) 5))
       (check! "lifecycle: options return to baseline after pair closes"
               (wait-until (lambda () (<= (windows-options-count) options-baseline)) 10))
       (check! "lifecycle: apartment activities return to baseline after pair closes"
               (wait-until (lambda () (<= (windows-apartment-activity-count) activity-baseline)) 10))))
   (lambda () (delete-directory/files lifecycle-dir))))

;; ---- Windows concurrent close: native completion precedes app teardown ----
(when (eq? (system-type 'os) 'windows)
  (define raw-open (dynamic-require 'glaze/webview/webview-windows 'open-webview))
  (define raw-close (dynamic-require 'glaze/webview/webview-windows 'close))
  (define raw-hwnd (dynamic-require 'glaze/webview/webview-windows 'win:webview-hwnd))
  (define entered (make-semaphore 0))
  (define proceed (make-semaphore 0))
  (define second-entered (make-semaphore 0))
  (define second-done (make-semaphore 0))
  (define close-calls 0)
  (define hwnd-at-notification 'not-called)
  (define w
    (raw-open "about:blank"
              #:title "Concurrent close"
              #:before-close (lambda ()
                               ;; The same owner may reenter without waiting.
                               (raw-close w)
                               (semaphore-post entered)
                               (sync/timeout 10 proceed))
              #:on-close (lambda ()
                           (set! close-calls (add1 close-calls))
                           (set! hwnd-at-notification (raw-hwnd w))
                           (raw-close w))))
  (define first (thread (lambda () (raw-close w))))
  (check! "concurrent close: first owner entered pre-close" (sync/timeout 5 entered))
  (define second
    (thread (lambda ()
              (semaphore-post second-entered)
              (raw-close w)
              (semaphore-post second-done))))
  (check! "concurrent close: second caller entered" (sync/timeout 5 second-entered))
  (check! "concurrent close: second caller waits for native cleanup" (not (sync/timeout 0.1 second-done)))
  (semaphore-post proceed)
  (check! "concurrent close: second caller returns" (sync/timeout 10 second-done))
  (check! "concurrent close: original owner returns" (sync/timeout 10 (thread-dead-evt first)))
  (check! "concurrent close: waiting caller terminates" (sync/timeout 5 (thread-dead-evt second)))
  (check! "concurrent close: native handle destroyed" (not (raw-hwnd w)))
  (check! "concurrent close: notification after destruction and exactly once"
          (and (= close-calls 1) (not hwnd-at-notification))))

;; ---- Windows asynchronous startup failure with no surviving window ----
;; Bypass the public open retry so the first real native failure is observed.
;; No sleeps inside a COM callback, and no synthetic interface pointers.
(when (eq? (system-type 'os) 'windows)
  (define raw-open (dynamic-require 'glaze/webview/webview-windows 'open-webview))
  (define raw-close (dynamic-require 'glaze/webview/webview-windows 'close))
  (define inject-abort
    (dynamic-require '(submod glaze/webview/webview-windows test-support) 'abort-startup-after-request))
  (define callback-counts
    (dynamic-require '(submod glaze/webview/webview-windows test-support) 'late-startup-callback-counts))
  (for ([phase (in-list '(environment controller))] [index (in-naturals)])
    (define before (callback-counts))
    (define activity-baseline (windows-apartment-activity-count))
    (define options-baseline (windows-options-count))
    (define events-baseline (windows-handler-count))
    (define close-calls 0)
    (define started (current-inexact-milliseconds))
    ;; The initiating transport/application may destroy its custodian
    ;; immediately after startup failure. The native completion pump must
    ;; survive that teardown without retaining application workers.
    (define initiating-custodian (make-custodian))
    (define result-channel (make-channel))
    (define initiator #f)
    (define failure
      (dynamic-wind
       void
       (lambda ()
         (set! initiator
               (parameterize ([current-custodian initiating-custodian])
                 (thread
                  (lambda ()
                    (define result
                      (with-handlers ([exn:fail? exn-message])
                        (define unexpected
                          (parameterize ([inject-abort phase])
                            (raw-open "about:blank"
                                      #:title "Injected startup abort"
                                      #:on-close (lambda () (set! close-calls (add1 close-calls))))))
                        (raw-close unexpected)
                        #f))
                    (channel-put result-channel (box result))
                    ;; Model the transport worker's continued lifetime until
                    ;; its owning application stops it.
                    (sync never-evt)))))
         (define result (sync/timeout 20 result-channel))
         (and result (unbox result)))
       (lambda () (custodian-shutdown-all initiating-custodian))))
    (check! (format "startup abort (~a): initiating custodian shut down" phase)
            (custodian-shut-down? initiating-custodian))
    (check! (format "startup abort (~a): initiating worker terminated" phase)
            (and initiator (sync/timeout 5 (thread-dead-evt initiator))))
    (check! (format "startup abort (~a): injected failure observed" phase)
            (and (string? failure)
                 (string-contains? failure (format "test: abort after ~a request" phase))))
    (check! (format "startup abort (~a): returns within normal startup budget" phase)
            (< (- (current-inexact-milliseconds) started) 18000))
    ;; Environment completion can occur inline during submission or later
    ;; through the message pump. Both must observe the published cancellation.
    (check! (format "startup abort (~a): real cancelled callback observed" phase)
            (wait-until (lambda () (> (list-ref (callback-counts) index) (list-ref before index))) 30))
    (when (eq? phase 'environment)
      (check! "startup abort (environment): no controller completion after cancellation"
              (= (second (callback-counts)) (second before))))
    (check! (format "startup abort (~a): native ownership retired" phase)
            (wait-until (lambda ()
                          (and (zero? (windows-completion-count))
                               (<= (windows-options-count) options-baseline)
                               (= (windows-handler-count) events-baseline)
                               (<= (windows-apartment-activity-count) activity-baseline)))
                        30))
    (check! (format "startup abort (~a): no application close callback" phase)
            (zero? close-calls)))
  ;; A fresh open after both aborted initializations must still work.
  (define recovery (open-webview "about:blank" #:title "Recovered startup"))
  (check! "startup abort: fresh window opens" (and (webview? recovery) (not (webview-closed? recovery))))
  (webview-close recovery))

;; ---- Windows profile appearance: observe the actual page media query ----
;; Do not modify a caller-configured shared profile in the test.
(when (and (eq? (system-type 'os) 'windows) (not (getenv "GLAZE_WEBVIEW2_DATA_DIR")))
  (define theme-dir (make-temporary-file "glaze-win-theme-~a" 'directory))
  (define explicit-themes-supported? #f)
  (define (with-theme-window proc #:appearance [appearance 'system] #:page [page ""])
    (define transport (start-native-transport #:api '() #:public-dir theme-dir))
    (dynamic-wind
     void
     (lambda ()
       (define w
         (open-webview (string-append (native-app-origin) page)
                       #:title "Windows appearance"
                       #:appearance appearance
                       #:width 400
                       #:height 300
                       #:native-transport transport))
       (dynamic-wind void (lambda () (proc w)) (lambda () (webview-close w))))
     (lambda () (native-transport-shutdown! transport))))
  (define (observes-theme? w mode)
    (wait-until (lambda () (equal? (webview-title w) (format "scheme-~a" mode))) 10))
  (dynamic-wind
   void
   (lambda ()
     (call-with-output-file
      (build-path theme-dir "index.html")
      (lambda (out)
        (display (string-append "<!doctype html><title>pending</title>"
                                "<script>const mq=matchMedia('(prefers-color-scheme: dark)');"
                                "function report(){document.title=mq.matches?'scheme-dark':'scheme-light';}"
                                "mq.addEventListener('change',report);report();</script>")
                 out)))
     (with-theme-window
      (lambda (a)
        (with-theme-window
         (lambda (b)
           (check! "theme: both media queries loaded"
                   (wait-until (lambda ()
                                 (and (member (webview-title a) '("scheme-dark" "scheme-light"))
                                      (member (webview-title b) '("scheme-dark" "scheme-light"))))))
           (define system-a (webview-title a))
           (define light? (webview-set-appearance! a 'light))
           (define dark? (webview-set-appearance! b 'dark))
           (set! explicit-themes-supported? (and light? dark?))
           (log (format "theme: explicit caption requests light=~s dark=~s" light? dark?))
           ;; Both hosted Windows architectures have demonstrated this
           ;; capability. An unexpected rejection there is a regression,
           ;; not permission to silently skip the central theme assertions.
           (when (equal? (getenv "GITHUB_ACTIONS") "true")
             (check! "theme: hosted Windows supports explicit schemes" explicit-themes-supported?))
           (unless explicit-themes-supported?
             (log "theme: explicit schemes unavailable; startup/shared-profile cases skipped"))
           (when light?
             (check! "theme: light observed by first page" (observes-theme? a 'light)))
           (when dark?
             (check! "theme: dark observed by second page" (observes-theme? b 'dark)))
           (when (and light? dark?)
             (check! "theme: independent profiles retain opposite schemes"
                     (and (observes-theme? a 'light) (observes-theme? b 'dark)))
             (check! "theme: live dark switch accepted" (webview-set-appearance! a 'dark))
             (check! "theme: live media-query change" (observes-theme? a 'dark))
             (check! "theme: second window remains dark" (observes-theme? b 'dark)))
           (check! "theme: restore system accepted" (webview-set-appearance! a 'system))
           (check! "theme: system restores original media query"
                   (wait-until (lambda () (equal? (webview-title a) system-a)) 10))
           (webview-close a)
           (when dark?
             (check! "theme: closing first window preserves second scheme"
                     (and (not (webview-closed? b)) (observes-theme? b 'dark))))))))
     ;; This document records its FIRST script-visible scheme and never
     ;; updates its title. A later correction cannot hide a startup error.
     (call-with-output-file
      (build-path theme-dir "startup.html")
      (lambda (out)
        (display (string-append "<!doctype html><title>pending</title>"
                                "<script>document.title=matchMedia('(prefers-color-scheme: dark)').matches"
                                "?'scheme-dark':'scheme-light';</script>")
                 out)))
     (when explicit-themes-supported?
       (for ([mode (in-list '(light dark))])
         (with-theme-window
          (lambda (w)
            (check! (format "theme: startup first document observes ~a" mode)
                    (observes-theme? w mode)))
          #:appearance mode
          #:page "startup.html"))
       ;; An explicitly configured data directory is treated as shared,
       ;; even if only one window currently uses it. Isolate this test
       ;; from the user's environment and never touch their real profile.
       (define profile-dir (make-temporary-file "glaze-shared-profile-~a" 'directory))
       (define test-env (environment-variables-copy (current-environment-variables)))
       (environment-variables-set! test-env
                                   #"GLAZE_WEBVIEW2_DATA_DIR"
                                   (string->bytes/utf-8 (path->string profile-dir)))
       (dynamic-wind
        void
        (lambda ()
          (parameterize ([current-environment-variables test-env])
            (with-theme-window
             (lambda (w)
               (define ready?
                 (wait-until (lambda () (member (webview-title w) '("scheme-dark" "scheme-light")))))
               (check! "theme: shared-profile page loaded" ready?)
               (when ready?
                 (define before (webview-title w))
                 (define opposite (if (equal? before "scheme-dark") 'light 'dark))
                 (check! "theme: shared-profile caption request accepted"
                         (webview-set-appearance! w opposite))
                 ;; Give the browser a chance to deliver a media-query
                 ;; change. The isolated-profile path would change it.
                 (define changed? (observes-theme? w opposite))
                 (check! "theme: shared-profile page scheme not changed"
                         (and (not changed?) (equal? (webview-title w) before)))
                 (check! "theme: shared-profile system request accepted"
                         (webview-set-appearance! w 'system)))))))
        (lambda ()
          ;; Evergreen can retain files briefly after controller Close.
          ;; Cleanup failure is diagnostic, not proof of a theme failure.
          (with-handlers ([exn:fail:filesystem?
                           (lambda (e) (log (format "theme: profile cleanup deferred: ~a" (exn-message e))))])
            (delete-directory/files profile-dir))))))
   (lambda () (delete-directory/files theme-dir))))

;; ---- native CSP enforcement (all desktop hosts) ----
;; An external same-origin script must execute and report whether the
;; inline script ran. Merely loading the page or inspecting headers does
;; not demonstrate browser enforcement.
(let ()
  (define csp-dir (make-temporary-file "glaze-csp-e2e-~a" 'directory))
  (dynamic-wind
   void
   (lambda ()
     (call-with-output-file
      (build-path csp-dir "index.html")
      (lambda (out)
        (display
         (string-append
          "<!DOCTYPE html><html><head><title>CSP test</title></head><body>"
          "<script>window.inlineExecuted=true;</script>"
          "<script src='/probe.js'></script></body></html>")
         out)))
     (call-with-output-file
      (build-path csp-dir "probe.js")
      (lambda (out)
        (display "document.title=window.inlineExecuted===true?'CSP inline ran':'CSP inline blocked';" out)))
     (for ([mode (in-list '(none enforced report-only combined))])
       (define enforced? (and (memq mode '(enforced combined)) #t))
       (define report-only? (and (memq mode '(report-only combined)) #t))
       (define policy "default-src 'self'; script-src 'self'; object-src 'none'")
       ;; A stricter report-only policy must not block the external probe,
       ;; even when an enforced policy is present on the same response.
       (define report-policy "default-src 'none'; script-src 'none'")
       (define transport
         (start-native-transport
          #:api '()
          #:public-dir csp-dir
          #:content-security-policy (and enforced? policy)
          #:content-security-policy-report-only (and report-only? report-policy)))
       (dynamic-wind
        void
        (lambda ()
          (define wv
            (open-webview (native-app-origin)
                          #:title "native CSP"
                          #:width 480
                          #:height 320
                          #:native-transport transport))
          (dynamic-wind
           void
           (lambda ()
             (define observed?
               (wait-until (lambda ()
                             (member (webview-title wv) '("CSP inline ran" "CSP inline blocked")))
                           30))
             (check! (format "native CSP (~a): external script reports" mode) observed?)
             (log (format "native CSP (~a): title=~s stats=~s"
                          mode (webview-title wv) (native-transport-stats transport)))
             (check! (format "native CSP (~a): inline execution matches policy" mode)
                     (equal? (webview-title wv)
                             (if enforced? "CSP inline blocked" "CSP inline ran"))))
           (lambda () (webview-close wv))))
        (lambda () (native-transport-shutdown! transport)))))
   (lambda () (delete-directory/files csp-dir))))

(if (null? failures)
    (begin
      (printf "[e2e] ALL PASS\n")
      (exit 0))
    (begin
      (printf "[e2e] FAILURES: ~a\n" (string-join (reverse failures) ", "))
      (exit 1)))
