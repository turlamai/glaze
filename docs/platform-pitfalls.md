# Platform pitfalls

**English** · This page records the non-obvious failure modes of the native
hosts (WebView, tray, dialogs, autolaunch, packaging), the local HTTP
adapter's hardening rules and the rules that came out of them. Architecture and trust boundaries live in
[architecture.md](architecture.md); signing prerequisites in
[production-signing.md](production-signing.md). Root `AGENTS.md` keeps only
the one-line invariants.

## Platform WebView matrix

| Platform | Backend | CI evidence |
| --- | --- | --- |
| Windows | Win32 + WebView2 COM FFI | real-window e2e |
| macOS | NSWindow + WKWebView objc FFI | local + CI real-window e2e |
| Linux | GtkWindow + WebKitGTK FFI | CI Xvfb real-window e2e |

Every backend exports the same procedures (`open-webview`, `supported?`,
`close`, `navigate`, `title`, `url`, `capture!`, `set-title!`, `set-size!`,
`set-fullscreen!`, `geometry`, `set-geometry!`, `screen-area`, `focus!`,
`set-menu!`, `closed?`); the public layer wraps them as `webview-*`.
`supported?` is a non-throwing probe, `open-webview` may throw when the
runtime cannot start, and verification getters return `#f` when a value is
not available yet.

## Missing WebView runtime

Public surface in `glaze/webview/main.rkt`: `webview-install-guidance`,
`webview-diagnostic`, `webview-last-error`;
`glaze/webview/startup-feedback.rkt` shows an OS error dialog in interactive
sessions (CI closes it automatically; `GLAZE_NO_STARTUP_DIALOG=1` disables
it). Windows needs the Edge WebView2 Runtime (Evergreen); Glaze ships
`WebView2Loader.dll` itself and the two must not be confused. Linux needs
GTK 3 + WebKitGTK + a graphical session (CI uses Xvfb). macOS WKWebView is
part of the OS; keep the initialisation error and environment details when
it fails.

When the WebView cannot start, the correct behaviour is: keep the real
exception, tell the user which runtime is missing or damaged, give the
install command or official download, show an OS-level dialog where
possible, stop startup, and shut down the local server that `run-app`
already started. `open-browser` stays available for help pages, OAuth and
support links only. `glaze-test/gui-first-test.rkt` guards this contract.

## Native transport (`#:transport 'native`)

Pages load from the controlled `glaze://app/` scheme and every bridge call
goes through the `glz1` message handler; no TCP port is involved. HTTP/SSE
is the development adapter. Key points:

- macOS (`glaze/native-transport.rkt`, `WKURLSchemeHandler`): the
  `NSURLResponse` **must use a bare media type** (`text/html`) plus a
  separate `textEncodingName`. A `MIMEType:` carrying `; charset=utf-8`
  commits the navigation but silently drops the body — blank page, no
  error. Responses are queued in `scheme-response-queue` and delivered by
  the shared pump thread on a later run-loop iteration, never synchronously
  inside `startURLSchemeTask:`.
- Windows (WebView2): every vtable slot is checked against the official
  `WebView2.h` in the Microsoft.Web.WebView2 nupkg before it is used.
  `PostWebMessageAsJson=32`, `add_WebMessageReceived=34`,
  `add_WebResourceRequested=55`, `AddWebResourceRequestedFilter=57`,
  `TryGetWebMessageAsString=5`, `WebResourceRequestedEventArgs.get_Request=3`
  / `put_Response=5`, `WebResourceRequest.get_Uri=3`,
  `Environment.CreateWebResourceResponse=4`, `AddScriptToExecuteOnDocumentCreated=27`.
  Event callbacks are two-pointer `Invoke(self, sender, args)`: build them
  with `make-com-event-handler`, never with an `_int32` second argument
  that truncates a 64-bit pointer. Resource bodies go through
  `SHCreateMemStream` (shcore.dll). GLZ1 responses are posted by the
  window pump thread via `PostWebMessageAsJson`.
- Linux (WebKitGTK): shares `window.webkit.messageHandlers` with WKWebView,
  so the webkit bootstrap branch is reused. Each window gets its own user
  content manager with the `glz1` handler; the scheme is registered on the
  default WebContext (process-wide) and dispatched by request webview.
  Bodies use `g_memory_input_stream_new_from_data` +
  `webkit_uri_scheme_request_finish`; delivery uses
  `webkit_web_view_evaluate_javascript` (WebKitGTK 2.40+, pump thread).
- Native mode has no token (the message handler is the trust boundary);
  capabilities still apply. Events arrive in `(seq, name, data)` batches via
  `window.__glz1Events`. `native-transport-shutdown!` must stay idempotent:
  both the host close path and `run-app` teardown call it and the control
  channel holds one item.

Coverage: `glaze-test/native-transport-test.rkt` (no window, all platforms),
the macOS section of `glaze-test/webview-test.rkt`, and the native section of
`scripts/webview-e2e.rkt` on all three platforms. The e2e set must cover at
least open, page load, title/url, screenshot, navigate, close and on-close.

## Windows WebView2 rules

- Read COM vtable function pointers with `_fpointer`; check the HRESULT of
  every out parameter before using it.
- AddRef the controller and CoreWebView2 interfaces inside the callback and
  keep them in the handle.
- Drive the initialisation chain from the message pump on one STA / Racket
  OS thread.
- Never add a vtable index without the SDK header. The hardest bug so far
  was a wrong `ICoreWebView2Controller::get_CoreWebView2` slot: it wrote a
  BOOL that was then used as an interface pointer and looked like a random
  COM lifetime crash.

## macOS WebView rules

- Load AppKit explicitly; a bare `racket` process does not guarantee it.
- Serve UI events through the non-blocking run-loop pump; never block the
  Racket OS thread for long.
- Windows share one pump; closing one window must not starve the others.
- A packaged `.app` and a bare `racket` process differ in lifecycle and
  activation; verify both paths after a backend change.

## Linux WebView rules

- `ffi-lib` cannot always resolve libraries by soname on Debian/Ubuntu
  multiarch, so the backend keeps a list of absolute-path fallbacks.
- Never call blocking `gtk_main`; use `g_main_context_iteration(..., FALSE)`.
- "library present" and "graphical session available" are two conditions.

## Loading native libraries

Use `ffi-lib*` from `glaze/ffi-discovery`, never a bare `ffi-lib`: it tries
several soname candidates (libpcap is `.so.1` on Fedora/Arch and `.so.0.8`
on Debian/Ubuntu), falls back to multiarch absolute paths, never raises and
exposes the reason through `ffi-lib-reason`. A missing native dependency is
a degradable capability (`supported?` → `#f` plus the reason), not a startup
crash: `--version`, `--doctor` and the GUI must come up and report it.

## Packaging

- Backends chosen at runtime (`webview`, `sys`, `tray`) are loaded with
  `dynamic-require` by `(system-type 'os)`, which `raco exe` cannot see.
  `build-app` passes `++lib` for the current platform's three backends
  (`platform-backend-modules` is the single source); projects that call
  `raco exe` themselves must do the same. A headless smoke test that
  `dynamic-require`s each backend and calls `supported?` catches the gap
  (gPTP Studio v1.0.0 shipped a deb without them).
- Windows GUI builds use `raco exe --gui`, so the user may never see
  stderr; that is why the startup error dialog exists.
- macOS: `build-app` assembles the `.app`; sign nested frameworks and
  dylibs first and the bundle last, not one `--deep` pass; do not enable
  hardened-runtime library validation under the ad-hoc identity `-`;
  notarise with `notarytool` and staple.
- Windows: `signtool` accepts a SHA-1 thumbprint or a subject; timestamps
  are RFC-3161 by default.
- A missing installer toolchain may fall back to zip/tar.gz with a loud
  warning. That is a distribution-format downgrade only; never copy the
  semantics to the application UI runtime.

## Update verification

`verify-file-sha256` returning `#f` means either "mismatch" or "could not
verify"; `#f` is never a success.

## Tray, dialogs, autolaunch

- Tray is an optional capability and may fall back to an inert stub; this
  never extends to the main WebView. Windows uses `Shell_NotifyIconW`,
  macOS `NSStatusItem`/`NSMenu`, Linux AppIndicator/GTK; the menu spec is
  `tray-protocol`. Do not hold the menu semaphore across a whole menu
  rebuild (tag allocation can deadlock), register and dispatch from the
  same action table, and note that accelerators work on macOS while
  Windows/Linux mostly display them.
- File dialogs: `NSOpenPanel`/`NSSavePanel`, comdlg32 wide-char APIs,
  `zenity`/`kdialog`. `#f` means the user cancelled; a missing backend is
  a different condition.
- Autolaunch: `SMAppService` (macOS 13+, packaged `.app`), HKCU Run,
  `~/.config/autostart`. Deep links: Info.plist at build time, HKCU protocol
  registration, desktop entry + `xdg-mime`.

## Local HTTP adapter hardening

The HTTP adapter serves the embedded WebView frontend (and curl/tests); it
is not the browser application model. `define-api-routes` produces the
Racket procedure, the validated route and the `/glaze/api.js` client from
one declaration. JSON object keys are symbols (`(hash-ref body 'delta)`).
Rules:

- The server binds loopback only; the Host header must be `127.0.0.1`,
  `localhost` or `[::1]`.
- Argument errors return 400 JSON, handler exceptions 500 JSON.
- `#:api-token` protects API and SSE; static assets and the bootstrap never
  leak it. `run-app` exchanges the one-time `?glaze-token=` URL for an
  HttpOnly cookie; programmatic clients send `X-Glaze-Token`.
- With `#:capability`, every route declares `#:permission` and an
  unauthorised handler never runs. Path and command scopes are
  deny-first and compare against `..` and existing symlink escapes.
- Built-in filesystem routes check `fs:read`/`fs:write` before the handler
  (copy and move check both ends); shell routes execute the program
  directly without a system shell, validate scope before creation, deny
  caller-supplied cwd/env by default, bound output and handles, and bind
  background handles to the capability; store routes check
  `store:read`/`store:write`, keep the root untraversable, write atomically
  and cache per capability; system routes authorise clipboard, notification,
  opener and OS/hostname separately; HTTP routes bound request/response
  size, total timeout and redirects and re-authorise every redirect target
  before connecting without forwarding credentials across origins; SQL
  routes bound the database root, connection count and result size,
  isolate connections per capability, refuse writes under `select`, and
  bind values instead of concatenating.
- The path resolver's app-id must not form a traversal; resource paths
  reject absolute paths, `..` and symlink escapes.
- A same-user local process can still read process memory; none of this is
  a hard isolation boundary.

## CLI surface

The dispatch table in `glaze-cli/cli.rkt` and `raco glaze help` are the
single source of truth; when a command is added or renamed, update the CLI
lists in both READMEs. `init` writes a `main.rkt` that calls `run-app`
inside `module+ main` and exports the route list from `glaze.rktd`, so
schema tools can load the module without starting the app; `dev` runs the
real `main.rkt`. There is no browser-only `serve` workflow; use
`start-server` or curl directly to probe an HTTP endpoint.
