#lang racket/base

;; run-app: the one-call entry that composes the whole Glaze stack —
;;
;;   (run-app #:public-dir "public" #:api (list (GET "api/ping" ...)))
;;
;; picks a free port, starts the server (static + JSON API), opens the native
;; WebView window, calls #:on-ready with the handle, and blocks until the app
;; quits. Returns (values 'webview shutdown); shutdown is a no-op if called
;; again after the normal quit path.
;;
;; The app is a state machine over a custodian:
;;
;;   starting -> ready -> running -> stopping -> stopped
;;
;; Standard streams: a packaged GUI app started from Explorer has no std
;; handles, and the Racket runtime answers the first stdio write by opening a
;; console window. run-app therefore runs with inert standard ports when the
;; process has none attached (glaze/private/win-stdio); a terminal keeps its
;; real stdio, and the file log sink is unaffected either way.
;;
;; Every app owns a custodian; resources spawned for the app (background
;; threads such as the update check) are reaped deterministically at quit.
;; Additional windows attach to the running app through open-app-window;
;; by default the app quits when its last window closes, and
;; #:quit-on-last-window? #f keeps a tray-resident app alive until
;; app-quit!. State changes broadcast 'app-state on the event bus when one
;; is wired.
;;
;; Native GUI is the application contract. If the platform WebView cannot
;; start, run-app stops the local server and propagates the actionable
;; startup error from glaze/webview. It never opens the system browser as a
;; fallback.

(require racket/random
         (only-in keel lifecycle-transition?)
         "api.rkt"
         "server.rkt"
         "capability.rkt"
         "events.rkt"
         "native-transport.rkt"
         "webview/main.rkt"
         "sys/main.rkt"
         "private/win-stdio.rkt"
         "private/close-completion.rkt")

(provide run-app
         make-api-token
         current-api-token
         glaze-app?
         current-app
         app-id
         app-state
         app-quit!
         app-windows
         app-window-count
         open-app-window
         appearance-route-path
         appearance-route
         set-app-appearance!)

;; ---- appearance the page can set (glaze#266) ----
;;
;; The page gets one built-in route, POST glaze/appearance with
;; {"mode": "system" | "light" | "dark"}, so a product no longer needs its
;; own api route plus an on-ready setter just to follow a theme switch in
;; its settings page. The generated /glaze/api.js exposes it as
;; glaze.api.glazeAppearance({ mode }) on both transports. The request
;; applies to every open window of the app and becomes the appearance of
;; windows opened later. run-app's #:appearance-route? #f leaves it out.
(define appearance-route-path "glaze/appearance")

;; Latest appearance per app; windows opened without an explicit
;; #:appearance inherit it.
(define app-appearance-registry (make-weak-hasheq))

(define (app-appearance app)
  (hash-ref app-appearance-registry app 'system))

;; Apply `mode` to every open window; returns the modes a backend refused
;; (GTK has no per-window override) so the caller can report honestly.
(define (set-app-appearance! app mode)
  (unless (memq mode '(system light dark))
    (raise-argument-error 'set-app-appearance! "(or/c 'system 'light 'dark)" mode))
  (when app (hash-set! app-appearance-registry app mode))
  ;; #f app (a route built outside run-app, e.g. for tests) has no windows.
  (for/list ([wv (in-list (if app (unbox (glaze-app-windows-box app)) '()))]
             #:unless (webview-set-appearance! wv mode))
    (webview-url wv)))

(define (appearance-route app)
  (POST appearance-route-path
        (lambda (req)
          (define body (request-json-body req))
          ;; JSON gives strings; accept the symbol spelling too so the same
          ;; handler works from Racket-side tests.
          (define raw (and (hash? body) (hash-ref body 'mode #f)))
          (define mode (cond [(string? raw) (string->symbol raw)]
                             [(symbol? raw) raw]
                             [else #f]))
          (if (memq mode '(system light dark))
              (hasheq 'ok #t
                      'appearance mode
                      'refused (set-app-appearance! app mode))
              (error-response 400 "mode must be system, light or dark" "invalid-args")))))

;; Random 32-hex-char capability token (racket/random's CSPRNG).
(define (make-api-token)
  (apply string-append
         (for/list ([b (in-list (bytes->list (crypto-random-bytes 16)))])
           (define s (number->string b 16))
           (if (= (string-length s) 1)
               (string-append "0" s)
               s))))

;; Bound by run-app so callbacks can read the active token (empty when the
;; API is open).
(define current-api-token (make-parameter ""))

;; ---- app record: the lifecycle kernel ----

;; start -> ready -> running -> stopping -> stopped (see module docs).
;; Native-mode bookkeeping for the running app: open-app-window needs the
;; route surface, the public dir, and the bus to mint per-window transports
;; (each window is its own identity; a window opened with #:capability gets
;; its own transport with exactly that authority).
(struct app-native (routes public-dir authority bus default-transport) #:transparent)

(struct glaze-app
        (id ; string identity (#:app-id or generated)
         state-box ; box of symbol
         state-sema ; serializes validated transitions + notifications
         custodian ; owns app-spawned resources; reaped at quit
         windows-box ; box of (listof webview?)
         windows-sema
         opening-windows ; token -> (cons initiating-thread completion-semaphore), under state-sema
         event-bus ; #f or event-bus? — gets 'app-state broadcasts
         quit-on-last-window?
         exit-sema ; posted by app-quit! / last-window close
         once-sema ; serializes teardown
         shut-down?-box ; teardown happens once
         [native-info #:mutable]) ; #f or app-native? — set in native mode
  #:transparent)

(define current-app (make-parameter #f))

(define (make-app #:app-id app-id
                  #:event-bus event-bus
                  #:quit-on-last-window? quit-on-last-window?
                  #:native-info [native-info #f])
  (glaze-app (or app-id (format "glaze-app-~a" (make-api-token)))
             (box 'starting)
             (make-semaphore 1)
             (make-custodian)
             (box '())
             (make-semaphore 1)
             (make-hasheq)
             event-bus
             quit-on-last-window?
             (make-semaphore 0)
             (make-semaphore 1)
             (box #f)
             native-info))

;; State reader: (app-state) reads the current app, (app-state app) an
;; explicit one.
(define (app-state [app (current-app)])
  (unless (glaze-app? app)
    (raise-argument-error 'app-state "glaze-app?" app))
  (unbox (glaze-app-state-box app)))

(define (app-id [app (current-app)])
  (unless (glaze-app? app)
    (raise-argument-error 'app-id "glaze-app?" app))
  (glaze-app-id app))

(define (try-app-state-transition! app expected next)
  ;; The expected state is part of the operation: a close/quit callback may
  ;; race run-app between ready and running. Losing that race is a harmless
  ;; #f, never an overwrite of the newer state. Keep the mutation and event
  ;; publication under one lock so observers see the same order as the state
  ;; machine.
  (unless (lifecycle-transition? expected next)
    (raise-arguments-error 'try-app-state-transition!
                           "transition is not allowed by keel"
                           "from"
                           expected
                           "to"
                           next))
  (call-with-semaphore
   (glaze-app-state-sema app)
   (lambda ()
     (cond
       [(not (eq? (unbox (glaze-app-state-box app)) expected)) #f]
       [else
        (set-box! (glaze-app-state-box app) next)
        (when (glaze-app-event-bus app)
          ;; Event payloads are jsexprs; the lifecycle state goes over the
          ;; wire as its string form.
          (bus-broadcast! (glaze-app-event-bus app) 'app-state (hasheq 'state (symbol->string next))))
        #t]))))

(define (transition-app-to-stopping! app)
  (call-with-semaphore
   (glaze-app-state-sema app)
   (lambda ()
     (define current (unbox (glaze-app-state-box app)))
     (cond
       [(memq current '(stopping stopped)) #f]
       [else
        (unless (lifecycle-transition? current 'stopping)
          (raise-arguments-error 'transition-app-to-stopping!
                                 "transition is not allowed by keel"
                                 "from"
                                 current
                                 "to"
                                 'stopping))
        (set-box! (glaze-app-state-box app) 'stopping)
        (when (glaze-app-event-bus app)
          (bus-broadcast! (glaze-app-event-bus app) 'app-state (hasheq 'state "stopping")))
        #t]))))

(define (app-quit! [app (current-app)])
  (unless (glaze-app? app)
    (raise-argument-error 'app-quit! "glaze-app?" app))
  (when (transition-app-to-stopping! app)
    (semaphore-post (glaze-app-exit-sema app))))

;; Admission and the transition to stopping share the same state lock.
;; The native open itself never holds that lock: callbacks may call app-quit!.
;; Teardown can therefore snapshot admitted opens once stopping is visible.
(define (call-with-window-opening app proc)
  (define token (gensym 'opening-window))
  (define done (make-semaphore 0))
  (dynamic-wind
   (lambda ()
     (call-with-semaphore
      (glaze-app-state-sema app)
      (lambda ()
        (define state (app-state app))
        (when (memq state '(stopping stopped))
          (raise-arguments-error 'open-app-window "the app has already quit" "state" state))
        (hash-set! (glaze-app-opening-windows app) token (cons (current-thread) done)))))
   (lambda () (call-with-continuation-barrier proc))
   (lambda ()
     (call-with-semaphore (glaze-app-state-sema app)
                          (lambda ()
                            (hash-remove! (glaze-app-opening-windows app) token)
                            (semaphore-post done))))))

(define (wait-for-window-openings! app report)
  (define pending
    (call-with-semaphore (glaze-app-state-sema app)
                         (lambda ()
                           (unless (memq (app-state app) '(stopping stopped))
                             (error 'wait-for-window-openings! "application is not stopping"))
                           (hash-values (glaze-app-opening-windows app)))))
  (for ([opening (in-list pending)])
    (define owner (car opening))
    (unless (eq? owner (current-thread))
      (unless (eq? (wait-for-close-completion (cdr opening) owner) 'completed)
        ;; A killed initiator may have left native resources behind. Report
        ;; that uncertainty; do not retry foreign resource release blindly.
        (report (exn:fail "window creation owner terminated before publication"
                          (current-continuation-marks))
                "app:window-open")))))

(define (app-windows [app (current-app)])
  (unless (glaze-app? app)
    (raise-argument-error 'app-windows "glaze-app?" app))
  (call-with-semaphore (glaze-app-windows-sema app) (lambda () (unbox (glaze-app-windows-box app)))))

(define (app-window-count [app (current-app)])
  (length (app-windows app)))

(define (register-window! app wv)
  (call-with-semaphore
   (glaze-app-windows-sema app)
   (lambda () (set-box! (glaze-app-windows-box app) (cons wv (unbox (glaze-app-windows-box app)))))))

(define (unregister-window! app wv)
  (call-with-semaphore (glaze-app-windows-sema app)
                       (lambda ()
                         (set-box! (glaze-app-windows-box app)
                                   (remq wv (unbox (glaze-app-windows-box app))))
                         (null? (unbox (glaze-app-windows-box app))))))

;; Return publication and close procedures sharing one per-window lock.
;; The close procedure returns true only for the first close of the last
;; registered window (including a close before publication).
(define (make-window-registration app)
  (define lock (make-semaphore 1))
  (define published-window #f)
  (define closed? #f)
  (values (lambda (wv)
            (call-with-semaphore lock
                                 (lambda ()
                                   (unless closed?
                                     (set! published-window wv)
                                     (register-window! app wv)))))
          (lambda ()
            (call-with-semaphore lock
                                 (lambda ()
                                   (cond
                                     [closed? #f]
                                     [else
                                      (set! closed? #t)
                                      (unregister-window! app published-window)]))))))

;; Open a window attached to the running app. Same window options as
;; open-window; the app tracks the handle so the quit policy (quit on last
;; window close vs tray-resident) can decide what a close means.
(define (open-app-window url
                         #:title [title "Glaze"]
                         #:width [width 1024]
                         #:height [height 768]
                         ;; #f (the default) follows the app's current
                         ;; appearance — run-app's #:appearance, or the last
                         ;; mode the page set through glaze/appearance.
                         #:appearance [appearance #f]
                         #:window-state [state-path #f]
                         #:native-transport [native-transport #f]
                         #:capability [capability #f]
                         #:on-close [user-on-close (lambda () (void))])
  (define app (current-app))
  (unless (glaze-app? app)
    (raise-arguments-error
     'open-app-window
     "no running app — open-app-window runs inside #:on-ready or after run-app started one"
     "app state"
     (if app
         (app-state app)
         "none")))
  (when (memq (app-state app) '(stopping stopped))
    (raise-arguments-error 'open-app-window "the app has already quit" "state" (app-state app)))
  (define effective-appearance (or appearance (app-appearance app)))
  (unless (memq effective-appearance '(system light dark))
    (raise-argument-error 'open-app-window "(or/c 'system 'light 'dark)" effective-appearance))
  (when (and capability (not (capability? capability)))
    (raise-argument-error 'open-app-window "(or/c #f capability?)" capability))
  (when (and capability (not (glaze-app-native-info app)))
    (raise-arguments-error 'open-app-window
                           "#:capability applies to native-mode apps"
                           "app transport"
                           "http"))
  (define reporter (current-glaze-error-reporter))
  (define app-csp-headers
    (if (glaze-app-native-info app)
        (native-transport-csp-headers (app-native-default-transport (glaze-app-native-info app)))
        '()))
  (when (and native-transport
             (pair? app-csp-headers)
             (not (equal? app-csp-headers (native-transport-csp-headers native-transport))))
    (raise-arguments-error 'open-app-window
                           "explicit native transport must preserve the application CSP"
                           "transport"
                           native-transport))
  ;; On the native transport every window is its own identity: a window
  ;; opened with #:capability gets its own transport with exactly that
  ;; authority (the host's per-window message handler already isolates its
  ;; page), while the default is the app-wide transport.
  (call-with-window-opening
   app
   (lambda ()
     (define window-transport
       (cond
         [native-transport native-transport]
         [capability
          (define info (glaze-app-native-info app))
          (parameterize ([current-custodian (glaze-app-custodian app)])
            (start-native-transport #:api (app-native-routes info)
                                    #:authority capability
                                    #:events (app-native-bus info)
                                    #:public-dir (app-native-public-dir info)
                                    #:content-security-policy
                                    (cond
                                      [(assoc "Content-Security-Policy" app-csp-headers)
                                       =>
                                       cdr]
                                      [else #f])
                                    #:content-security-policy-report-only
                                    (cond
                                      [(assoc "Content-Security-Policy-Report-Only" app-csp-headers)
                                       =>
                                       cdr]
                                      [else #f])))]
         [(glaze-app-native-info app) (app-native-default-transport (glaze-app-native-info app))]
         [else #f]))
     ;; Native close may run before open-window returns its handle.
     (define-values (publish! close!) (make-window-registration app))
     (define wv
       (open-window url
                    #:title title
                    #:width width
                    #:height height
                    #:appearance effective-appearance
                    #:window-state state-path
                    #:native-transport window-transport
                    #:on-close (lambda ()
                                 (with-handlers ([exn:fail? (lambda (e) (reporter e "app:on-close"))])
                                   (user-on-close))
                                 (when (and (close!) (glaze-app-quit-on-last-window? app))
                                   (app-quit! app)))))
     (publish! wv)
     wv)))

(define max-port-attempts 50)

(define (start-server-on-free-port #:public-dir public-dir
                                   #:api api-routes
                                   #:events [event-bus #f]
                                   #:api-token [api-token #f]
                                   #:capability [authority #f]
                                   #:max-body-size [max-body-size (* 8 1024 1024)]
                                   #:content-security-policy [csp #f]
                                   #:content-security-policy-report-only [csp-report-only #f])
  (let loop ([attempts 0])
    (define candidate (+ 20000 (random 45000)))
    (with-handlers ([exn:fail:network? (lambda (e)
                                         (if (< attempts max-port-attempts)
                                             (loop (add1 attempts))
                                             (raise e)))])
      (start-server #:port candidate
                    #:public-dir public-dir
                    #:api api-routes
                    #:events event-bus
                    #:api-token api-token
                    #:capability authority
                    #:max-body-size max-body-size
                    #:content-security-policy csp
                    #:content-security-policy-report-only csp-report-only))))

;; run-app defaults to a token-protected bridge: the loopback port is
;; reachable by every web page in every browser, so an open local API is a
;; drive-by CSRF target. The WebView receives its cookie through the
;; ?glaze-token= bootstrap transparently; programmatic clients use the
;; X-Glaze-Token header or the same bootstrap URL. Pass #:api-token #f
;; explicitly to run a fully open bridge (dev tooling, trusted kiosk apps).
(define (run-app #:public-dir [public-dir "public"]
                 #:api [api-routes '()]
                 #:port [port #f]
                 #:title [title "Glaze"]
                 #:width [width 1024]
                 #:height [height 768]
                 #:events [event-bus #f]
                 #:api-token [api-token #t]
                 #:capability [authority #f]
                 #:max-body-size [max-body-size (* 8 1024 1024)]
                 #:content-security-policy [csp #f]
                 #:content-security-policy-report-only [csp-report-only #f]
                 #:quit-on-last-window? [quit-on-last-window? #t]
                 #:on-close [user-on-close (lambda () (void))]
                 #:on-error [on-error #f]
                 #:current-version [current-version "0.0.0"]
                 #:app-id [app-id #f]
                 #:appearance [appearance 'system]
                 ;; Register the built-in POST glaze/appearance route the
                 ;; generated api.js exposes as glaze.api.glazeAppearance.
                 ;; #f when a product wants its own appearance route under
                 ;; that path.
                 #:appearance-route? [appearance-route? #t]
                 #:window-state [window-state-option #f]
                 #:transport [transport 'http]
                 #:on-ready [on-ready (lambda (wv url) (void))])
  (call-with-headless-stdio
   (lambda ()
     (when (and authority (not (capability? authority)))
       (raise-argument-error 'run-app "(or/c #f capability?)" authority))
     (unless (memq appearance '(system light dark))
       (raise-argument-error 'run-app "(or/c 'system 'light 'dark)" appearance))
     (unless (memq transport '(http native))
       (raise-argument-error 'run-app "(or/c 'http 'native)" transport))
     (define native? (eq? transport 'native))
     ;; Native backend startup checks whether policy-bearing responses are supported.
     ;; The native transport has no listener to protect: the message handler is
     ;; the trust boundary, so no token is minted and #:port is meaningless.
     (when (and native? port)
       (raise-arguments-error 'run-app "#:port is meaningless with #:transport 'native" "port" port))
     (define state-path
       (cond
         [(not window-state-option) #f]
         [(eq? window-state-option #t)
          (unless (and (string? app-id) (not (string=? app-id "")))
            (raise-arguments-error 'run-app
                                   "#:app-id is required when #:window-state is #t"
                                   "app-id"
                                   app-id))
          (default-window-state-path app-id)]
         [(path-string? window-state-option) window-state-option]
         [else (raise-argument-error 'run-app "(or/c #f #t path-string?)" window-state-option)]))
     (define token
       (cond
         [native? #f]
         [(string? api-token) api-token]
         ;; A capability cannot work without a token: start-server would reject
         ;; it, so #f under authority still mints one (historical contract).
         [(or authority (eq? api-token #t)) (make-api-token)]
         [else #f]))
     ;; Native transport: dispatch threads live under the app custodian and the
     ;; error reporter matches run-app's, so handler failures surface the same
     ;; way on both transports. The transport and its parameters are recorded
     ;; on the app so open-app-window can mint per-window identities.
     (define app
       (make-app #:app-id app-id #:event-bus event-bus #:quit-on-last-window? quit-on-last-window?))
     ;; Windows opened later follow the app's appearance (see
     ;; appearance-route above); run-app's #:appearance is its starting value.
     (hash-set! app-appearance-registry app appearance)
     (define routes
       (if appearance-route?
           (cons (appearance-route app) api-routes)
           api-routes))
     (define native-transport-handle
       (and native?
            (parameterize ([current-custodian (glaze-app-custodian app)]
                           [current-glaze-error-reporter (or on-error (current-glaze-error-reporter))]
                           ;; Route handlers run on transport worker threads;
                           ;; binding current-app here lets them open windows
                           ;; (open-app-window) for the running app.
                           [current-app app])
              (define nt
                (start-native-transport #:api routes
                                        #:authority authority
                                        #:events event-bus
                                        #:public-dir public-dir
                                        #:content-security-policy csp
                                        #:content-security-policy-report-only csp-report-only))
              (set-glaze-app-native-info! app
                                          (app-native routes public-dir authority event-bus nt))
              nt)))
     (define-values (actual-port raw-shutdown)
       (if native?
           (values #f void)
           (if port
               (start-server #:port port
                             #:public-dir public-dir
                             #:api routes
                             #:events event-bus
                             #:api-token token
                             #:capability authority
                             #:max-body-size max-body-size
                             #:content-security-policy csp
                             #:content-security-policy-report-only csp-report-only)
               (start-server-on-free-port #:public-dir public-dir
                                          #:api routes
                                          #:events event-bus
                                          #:api-token token
                                          #:capability authority
                                          #:max-body-size max-body-size
                                          #:content-security-policy csp
                                          #:content-security-policy-report-only csp-report-only))))
     (define url
       (if native?
           "glaze://app/"
           (format "http://127.0.0.1:~a/" actual-port)))
     ;; Capability URL: the one-time ?glaze-token= bootstrap exchanges the token
     ;; for an HttpOnly cookie and redirects to the clean URL. Without it the
     ;; page would have no way to receive the token (api.js deliberately no
     ;; longer hands it out); programmatic clients use the X-Glaze-Token header.
     (define open-url
       (if (and token (not native?))
           (format "~a?glaze-token=~a" url token)
           url))
     ;; Once-only teardown: the semaphore serializes concurrent callers; the
     ;; flag turns a second call (after the normal quit path) into a no-op
     ;; instead of a second raw-shutdown / custodian kill.
     (define (teardown)
       (call-with-semaphore
        (glaze-app-once-sema app)
        (lambda ()
          (unless (unbox (glaze-app-shut-down?-box app))
            (set-box! (glaze-app-shut-down?-box app) #t)
            ;; keel's lifecycle: every exit goes through
            ;; stopping — startup and on-ready failures
            ;; included.
            (transition-app-to-stopping! app)
            ;; Release the single-instance claim before the
            ;; native teardown. A lingering WebView2/window
            ;; cleanup must not block the next launch (#124).
            (with-handlers ([exn:fail? (lambda (_) (void))])
              (release-single-instance! (app-id app)))
            ;; Stop admission before taking the window snapshot. An admitted
            ;; open must publish or fail while the transport is still alive.
            (wait-for-window-openings! app (or on-error (current-glaze-error-reporter)))
            ;; Leftover windows (quit via app-quit! or a raising path) close
            ;; here, on the caller's thread — the thread run-app was called
            ;; on, which owns the native window calls.
            (define leftover
              (call-with-semaphore (glaze-app-windows-sema app)
                                   (lambda ()
                                     (define wvs (unbox (glaze-app-windows-box app)))
                                     (set-box! (glaze-app-windows-box app) '())
                                     wvs)))
            (for ([wv (in-list leftover)])
              (with-handlers ([exn:fail? (lambda (_) (void))])
                (webview-close wv)))
            (raw-shutdown)
            (when native-transport-handle
              (with-handlers ([exn:fail? (lambda (_) (void))])
                (native-transport-shutdown! native-transport-handle)))
            (custodian-shutdown-all (glaze-app-custodian app))
            (unless (try-app-state-transition! app 'stopping 'stopped)
              (error 'run-app "application did not reach stopping before teardown"))))))
     (parameterize ([current-api-token (or token "")]
                    [current-glaze-error-reporter (or on-error (current-glaze-error-reporter))]
                    [current-app app])
       ;; Callbacks may fire on backend threads that never entered this
       ;; parameterize; capture the reporter once so on-error applies to them.
       (define reporter (current-glaze-error-reporter))
       ;; The first window. open-app-window's on-close unregisters it and, per
       ;; the quit policy, quits the app when the last window closes.
       (define (make-on-close)
         (lambda ()
           ;; A user on-close hook that raises must never leave run-app blocked
           ;; forever: report and finish the close.
           (with-handlers ([exn:fail? (lambda (e) (reporter e "app:on-close"))])
             (user-on-close))))
       ;; Update checks are the backend's job over an Ed25519-signed feed
       ;; (glaze/update's fetch-update-manifest path); run-app itself never
       ;; polls an unsigned manifest. The 'update-available bus event remains
       ;; the contract for hosts that run their own signed checker.
       ;; If native GUI startup fails, never leave the local HTTP server
       ;; behind. open-window's exception contains the platform-specific
       ;; install/repair instructions; preserve it unchanged.
       (define wv
         (with-handlers ([exn:fail? (lambda (e)
                                      (teardown)
                                      (raise e))])
           (open-app-window open-url
                            #:title title
                            #:width width
                            #:height height
                            #:appearance appearance
                            #:window-state state-path
                            #:native-transport native-transport-handle
                            #:on-close (make-on-close))))
       ;; The first close callback can race startup. Only the thread that still
       ;; owns starting may enter ready and call on-ready; a concurrent quit has
       ;; already moved the app to stopping and posted exit-sema.
       (when (try-app-state-transition! app 'starting 'ready)
         ;; #:on-ready runs before the event loop owns the window: an exception
         ;; here must tear the window AND the server down, or both outlive
         ;; run-app. open-app-window is main-thread land; on-ready is called on
         ;; run-app's caller thread, the same one.
         (with-handlers ([exn:fail? (lambda (e)
                                      (teardown)
                                      (raise e))])
           (on-ready wv url))
         ;; app-quit! is valid inside on-ready. In that case ready -> stopping
         ;; already won and this conditional transition intentionally loses.
         (try-app-state-transition! app 'ready 'running))
       (sync (glaze-app-exit-sema app))
       (teardown)
       (values 'webview teardown)))))

(module+ test
  (require rackunit)

  ;; A quit racing the ready -> running handoff must win without letting the
  ;; startup thread overwrite stopping. This is the small, headless test for
  ;; the race that native-window CI cannot schedule deterministically.
  (define test-app (make-app #:app-id "lifecycle-test" #:event-bus #f #:quit-on-last-window? #t))
  (check-true (try-app-state-transition! test-app 'starting 'ready))
  (check-true (transition-app-to-stopping! test-app))
  (check-false (try-app-state-transition! test-app 'ready 'running))
  (check-equal? (app-state test-app) 'stopping)
  (check-true (try-app-state-transition! test-app 'stopping 'stopped))
  (check-exn exn:fail? (lambda () (try-app-state-transition! test-app 'stopped 'running)))

  ;; Simulate backend close before returning a handle without a native GUI.
  (define resident (make-app #:app-id "registration-test" #:event-bus #f #:quit-on-last-window? #f))
  (define-values (publish-early! close-early!) (make-window-registration resident))
  (check-true (close-early!))
  (publish-early! 'early)
  (check-equal? (unbox (glaze-app-windows-box resident)) '())
  (check-false (close-early!))

  ;; Closing a registered window must leave other windows intact.
  (define-values (publish-a! close-a!) (make-window-registration resident))
  (define-values (publish-b! close-b!) (make-window-registration resident))
  (publish-a! 'a)
  (publish-b! 'b)
  (check-false (close-a!))
  (check-equal? (unbox (glaze-app-windows-box resident)) '(b))
  (check-false (close-a!))
  (check-true (close-b!))
  (check-equal? (unbox (glaze-app-windows-box resident)) '())
  (check-false (close-b!))

  ;; Resident apps can distinguish an empty window set from an app exit.
  (define snapshot-app
    (make-app #:app-id "snapshot-app-test" #:event-bus #f #:quit-on-last-window? #f))
  (check-equal? (app-windows snapshot-app) '())
  (check-equal? (app-window-count snapshot-app) 0)
  (register-window! snapshot-app 'first)
  (define snapshot (app-windows snapshot-app))
  (register-window! snapshot-app 'second)
  (check-equal? snapshot '(first))
  (check-equal? (app-window-count snapshot-app) 2)
  (check-false (unregister-window! snapshot-app 'first))
  (check-true (unregister-window! snapshot-app 'second))
  (check-equal? (app-window-count snapshot-app) 0)
  (parameterize ([current-app snapshot-app])
    (check-equal? (app-windows) '()))
  (custodian-shutdown-all (glaze-app-custodian snapshot-app))

  ;; The shutdown snapshot must include an admitted open even if it had not
  ;; returned its handle when quit was requested. No native GUI is needed.
  (test-case "quit drains admitted opens before snapshot and rejects new ones"
    (define app (make-app #:app-id "opening-race" #:event-bus #f #:quit-on-last-window? #f))
    (define entered (make-semaphore 0))
    (define proceed (make-semaphore 0))
    (define result (make-channel))
    (define opener
      (thread (lambda ()
                (call-with-window-opening app
                                          (lambda ()
                                            (semaphore-post entered)
                                            (sync proceed)
                                            (register-window! app 'late-window))))))
    (check-not-false (sync/timeout 5 entered))
    (app-quit! app)
    (check-exn exn:fail? (lambda () (call-with-window-opening app void)))
    (define waiter
      (thread (lambda ()
                (wait-for-window-openings! app (lambda (e context) (raise e)))
                (channel-put result (app-windows app)))))
    (check-false (sync/timeout 0.1 result))
    (semaphore-post proceed)
    (check-equal? (sync/timeout 5 result) '(late-window))
    (check-not-false (sync/timeout 5 (thread-dead-evt opener)))
    (check-not-false (sync/timeout 5 (thread-dead-evt waiter)))
    (custodian-shutdown-all (glaze-app-custodian app)))

  (test-case "failed open retires its admission"
    (define app (make-app #:app-id "opening-failure" #:event-bus #f #:quit-on-last-window? #f))
    (check-exn exn:fail?
               (lambda () (call-with-window-opening app (lambda () (error 'test "failure")))))
    (check-equal? (hash-count (glaze-app-opening-windows app)) 0)
    (app-quit! app)
    (wait-for-window-openings! app (lambda (e context) (raise e)))
    (custodian-shutdown-all (glaze-app-custodian app))))
