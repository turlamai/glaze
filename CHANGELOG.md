# Changelog

All notable changes to Glaze will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/),
and this project adheres to [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added

- `raco glaze init` now generates a complete release kit: `VERSION`, `info.rkt`
  (version carriers for `check-release-version`), `CHANGELOG.md`, a README
  Install section, `scripts/update-keys.sh`, `scripts/make-update-manifest.sh`
  (trust-root guarded), `tests/update-test.rkt`, a fail-closed
  `app/update.rkt` + `shared/update.rktd` update client, and real
  `.github/workflows/ci.yml` / `release.yml` (three-platform build on a `v*`
  tag, Developer ID signing with fail-closed tag behaviour, signed update
  feed, draft GitHub release). Pass `--without-updates` to leave out only the
  in-app update client.
- `raco glaze updater-keygen --pin-config <rktd> --key-id <id>` pins the public
  key (`shared/update-public.pem`) and key id into the generated trust root.
- `raco glaze doctor --release` runs the in-repository release gate: every kit
  file present and wired, and the update trust root either fully unpinned
  (skip) or fully configured (pass); a partial trust root fails.

### Fixed

- Windows: `#:appearance 'system` now follows the user's "apps use light
  theme" setting for the title bar. It used to request the dark caption
  unconditionally, which produced a dark title bar over a light page (or
  a light title bar over a dark page when the page pinned its own theme)
  on light-mode systems. The preference is re-read on every system theme
  change while the window is open.

### Changed

- Reduce root `AGENTS.md` to the family library skeleton (positioning,
  source map, required validation, invariants, family contracts, current
  decisions). Native-host pitfalls, packaging rules, local HTTP hardening
  and the CLI surface contract move to `docs/platform-pitfalls.md` (#267).
- Windows windows opened with the default `#:devtools? #f` now behave like an
  application instead of a browser tab: WebView2's Ctrl+wheel zoom, pinch
  zoom, swipe navigation and default context menu are switched off before the
  first navigation (slots verified against WebView2.h 1.0.2903.40). macOS
  drops pinch-to-zoom magnification and Linux drops swipe navigation and the
  default context menu the same way; `#:devtools? #t` keeps the browser
  behaviour together with the inspector. The macOS context menu is unchanged
  (#266).
- New `webview-eval!` runs a piece of JavaScript in the page from any Racket
  thread (queued to the window's UI thread; WebView2 ExecuteScript slot 29,
  WKWebView evaluateJavaScript, WebKitGTK evaluate_javascript), so a host can
  reach the page without it polling (#266).
- `run-app` registers a built-in `POST glaze/appearance` route
  (`{"mode": "system" | "light" | "dark"}`) that the generated `/glaze/api.js`
  exposes as `glaze.api.glazeAppearance({ mode })`; it applies to every open
  window and to windows opened later. `#:appearance-route? #f` opts out
  (#266).

- Require a first-class signed component (`app`, `cli`, or `tool`) on every
  update artifact. Reject missing components and duplicate artifact identities.
  Release verification now uses `platform:arch:installer:component` targets.
  This intentionally replaces the pre-1.0 artifact constructor and feed contract;
  no compatibility shim is provided.

### Added

- Select the signed update artifact by installed package format with optional
  `select-update #:installer`, without falling back to a different format.
- Delegate artifact and manifest HTTPS transport to Waybill, with bounded
  connection, stall and total deadlines, scoped CA trust and cancellation.
  Artifact transfers report cumulative progress and publish only verified
  bytes. Keep Glaze's existing schema-1 signature and key-ID checks.

- Add experimental `glaze/managed-update`: single-operation asynchronous
  signed update checks and downloads, immutable status, scoped cancellation,
  configurable transfer limits and bounded waiting.
- Add experimental `glaze/update-transaction` for explicitly authorized,
  authenticated unmanaged single-file updates through Waybill. Reject
  rollback-disallowed feeds; keep restart failure distinct from precommit
  rollback. Native installer and directory migration remain separate gates.
- Raise the Waybill dependency floor to the catalog-qualified 0.4.2
  maintenance release. Its transfer and installation security fixes are
  inherited rather than copied into Glaze.
- Run the real HackDigest packaged consumer canary for runtime, build and
  dependency changes in main-targeted PRs, not just workflow edits.

### Fixed

- Windows WebView2: retain owned COM interfaces explicitly and release them
  in dependency order. Use shared callback vtables and reference-counted
  handler retirement; free synchronous Win32 scratch allocations and avoid
  one COM initialization reference per window.
- Windows appearance: apply the requested page color scheme before initial
  navigation when the runtime exposes the profile API. Refresh it after
  system theme notifications and preserve title-bar-only fallback on
  unsupported runtimes. Do not mutate an explicitly configured shared
  WebView2 data directory's profile preference.
- Windows startup cancellation: gate callbacks after a failed open, retire
  late controller/environment completion ownership, and keep the
  exceptional completion pump independent of the originating application
  worker's custodian.
- Windows close: save window geometry before native teardown and notify the
  application after the teardown attempt. Serialize concurrent close
  callers, avoid reentrant waits and report an interrupted owner without
  blindly retrying native releases.
- Application shutdown: stop admitting new window opens before draining
  operations already admitted, taking the registered-window snapshot and
  shutting down transports.

### Runtime policy

- Keep a single Windows STA initialization reference for the owning native
  thread's lifetime; do not automatically call `CoUninitialize` when the
  last window closes. Native interface and handler ownership must still
  retire independently. See [runtime ownership](docs/architecture.md#windows-webview2-ownership)
  for limits on interrupted teardown, indefinitely blocked owners and
  explicit backend shutdown.

## [0.20.0] - 2026-12-05

### Runtime reliability fixes

- Reject unsafe dot-only window-state identifiers and malformed persisted
  JSON with trailing data.
- Require an exact native-resource origin boundary and contain invalid
  decoded path components without throwing through resource callbacks.
- Release temporary Windows UTF-16 inputs after synchronous native calls,
  including bridge messages, resource responses, navigation, window titles
  and menu labels.
- Scope Windows menu commands and native menu ownership to each window;
  release replaced menus, preserve the installed menu after construction
  failure, and cover replacement and multi-window isolation in native E2E.
- Strengthen the Linux AppImage launch gate by observing the visible
  native window and process liveness rather than requiring log output.
- Verify each release asset against its original producer checksum before
  publishing the final SHA256SUMS; test the verification gate in regular CI.


- Reuse Keel 0.4 SemVer precedence (new minimum dependency); correct non-decimal prerelease identifier ordering, preserve Glaze update channels and the signed JSON format.

- Security: verify signed update payload bytes and expected key ID before parsing manifest JSON; keep the unverified inspection API and v1 wire format unchanged.

### Added

- Scoped idle-sleep protection via `glaze/power`: independent assertion tokens,
  exception-safe task scopes, macOS IOKit and Windows power requests, and Linux
  logind system-sleep inhibitors. Linux display assertions are not supported.
  macOS background UI activity no longer implicitly prevents idle sleep.

- Optional enforced and report-only CSP headers on HTTP static resources
  via `start-server`; reject empty/control-character header values before
  binding the listener. `run-app` forwards both options for HTTP and native
  WebView2, WKWebView and WebKitGTK responses. Linux requires response
  APIs and matching libsoup, otherwise startup fails. Per-window
  transports inherit the application policy.

- Stable `glaze/core` and `glaze/app` window snapshot queries
  `app-windows` and `app-window-count` for resident and multi-window apps.
  Queries synchronize with the window registry without extending the legacy
  `glaze` facade. A snapshot does not guarantee future window liveness.

- `raco glaze build --replace-upgrade-code <guid>` (repeatable; `build-app
  #:replace-upgrade-codes`, glaze#173): the Windows MSI takes over a product
  from another installer family, typically the previous packaging stack,
  whose `UpgradeCode` was derived from a different identifier. Each code
  becomes an `Upgrade` row with no version ceiling, so the takeover also
  works when the new stack restarted version numbering below the old one;
  `MajorUpgrade`'s `RemoveExistingProducts` uninstalls the legacy product
  before the new files land. Codes are normalized to the braced upper-case
  form; a malformed one is a contract error. Without the flag the two
  products coexist in Installed apps and share one directory with mixed
  files (seen with Taskly 0.2.13 -> 0.1.0). MSI only. Lifecycle check:
  `scripts/windows-installer-replace-smoke.ps1` in the package job builds a
  legacy MSI with a higher version and a marker file, installs it, installs
  the new package, and asserts the legacy product is gone.

- Host-owned OS Now Playing capability (glaze#153): new reviewed layer
  `glaze/now-playing` (also re-exported by `glaze/services`) with
  `now-playing-supported?`, `now-playing-set!`, `now-playing-clear!`,
  `now-playing-info`, `now-playing-os-info`,
  `now-playing-set-command-handler!`. macOS publishes through the public
  `MediaPlayer.framework` (`MPNowPlayingInfoCenter` +
  `MPRemoteCommandCenter`) and reads `nowPlayingInfo` back; Linux owns an
  MPRIS2 name over GIO/GDBus on the session bus with root/player
  interfaces, `PropertiesChanged`/`Seeked` signals, command dispatch and
  a real bus property readback; Windows stays an inert stub because the
  WebView2 web MediaSession → SMTC bridge is the verified path there.
  Missing libraries or session bus degrade to `supported?` → `#f`, never
  a startup crash. `now-playing-os-info` gives acceptance runs OS-surface
  evidence instead of trusting the publish call. Backends are embedded by
  `platform-backend-modules`; contract, normalization and per-platform
  round-trips are gated by `glaze-test/now-playing-test.rkt` on all three
  CI platforms. Docs: `docs/now-playing.md` / `.zh-CN.md`.

- Linux packages honor a product icon (glaze#151): `raco glaze build
  --icon <path.png>` (and `build-app #:icon`) now flows the PNG into the
  deb/rpm hicolor entry and the AppImage/AppDir root icon, staged verbatim
  in the hicolor bucket matching its IHDR dimensions; the rpm `%files`
  entry follows that bucket. Without a PNG the generated placeholder
  stays in 64x64 exactly as before. Windows `.ico` / macOS `.icns`
  handling is unchanged.

- `GLAZE_ALLOW_PROGRAMMATIC_PLAYBACK=1` acceptance-only escape hatch
  (glaze#143): relaxes the WebView autoplay gesture gate for the current
  process so real-window acceptance harnesses can start media from
  synthetic clicks. Windows passes `--autoplay-policy=no-user-gesture-required`
  through a hand-built `ICoreWebView2EnvironmentOptions` COM object (the
  bundled loader does not export `CreateCoreWebView2EnvironmentOptions`;
  vtable order verified against WebView2.h 1.0.2903.40, and the environment
  rejects a null/empty `TargetCompatibleBrowserVersion` with E_INVALIDARG,
  so the object reports the installed evergreen runtime version); macOS sets
  `mediaTypesRequiringUserActionForPlayback = 0` on the WKWebView
  configuration; WebKitGTK sets `media-playback-requires-user-gesture =
  false`. Default off on all three backends; shipped apps must never set it.

- `raco glaze compliance [--json] [--out DIR]` generates a CycloneDX 1.5
  SBOM (`glaze-sbom.cdx.json`) and third-party notices
  (`glaze-notices.txt`) for the installed glaze dependency closure and runs
  a license audit. The audit fails closed (exit 1) on any rejected
  (strong-copyleft / source-available) or unknown license. Declared licenses
  are always audited; the Racket main distribution — installation-scope
  packages and built-in core collections such as `racket`/`pkg-lib` that
  carry no license field — inherits the distribution's Apache-2.0 OR MIT
  baseline, while a user-scope catalog dependency with no declared license
  still fails closed. Platform-conditional dependencies for foreign
  platforms are excluded from the closure. The SBOM is deterministic (no
  timestamp) so release diffs stay clean. Borrowed from rivet's
  `compliance` command.
- `raco glaze support-bundle [--out FILE]` collects a redacted diagnostic
  ZIP (environment facts, the doctor report, the project inspect report
  when run inside a glaze project, and bounded window-state/log files from
  the glaze config tree) for issue reports. Every string is redacted
  against the real account profile roots (`USERPROFILE`/`HOME`, not just
  Racket's redirectable home-dir) in native, backslash-escaped, and
  forward-slash spellings, so a shared bundle does not leak the username or
  absolute paths. Borrowed from rivet's `support-bundle` command.
- The package CI gains a license-compliance gate, and the source release
  job ships the SBOM + notices (with sha256 sidecars) as release assets;
  the required source-package inventory now covers the compliance and
  support-bundle modules. `doctor`'s machine-readable report is factored
  into `doctor-jsexpr` so `doctor --json` and `support-bundle` always
  describe the same package table.
- `raco glaze acceptance [--json] [--out FILE]` runs the headless acceptance
  gates that are meaningful on any platform (doctor usability and the
  compliance license audit) and emits one bounded, self-describing evidence
  report. `raco glaze matrix <report>... [--json] [--out FILE]` folds the
  per-platform reports into the G4 cross-platform conformance matrix with a
  fail-closed rollup: a failed leg, a malformed report, an unreadable file,
  conflicting duplicate legs, or no evidence at all all exit 1. The
  coldsmoke packaged acceptance report now carries the same envelope, so it
  folds as an additional gate. Borrowed from rivet's `acceptance` / `matrix`
  commands.
- The package CI emits per-platform acceptance evidence and a new `matrix`
  job folds it into a `glaze-acceptance-matrix` artifact, failing closed
  when any platform's evidence is missing or any leg failed; the required
  source-package inventory now covers the acceptance and matrix modules.
- `raco glaze clean [project-dir] [--out DIR] [--compiled] [--dry-run] [--json]`
  removes build artifacts safely: by default the generated `dist/` output
  directory (the same path `inspect` reports), `--out DIR` for a custom build
  output, and `--compiled` to also clear the project-root `compiled/` bytecode
  cache. A pure core plans removals fail-closed — a target must be a non-empty
  relative path strictly inside the project root, never the root itself or an
  escape — and the shell deletes only when every target is safe, removing files
  and links as links so a generated directory that is a junction cannot redirect
  cleanup into source. `--dry-run` reports the plan without deleting. Borrowed
  from rivet's `clean` command.
- `raco glaze check-release-version [<tag>] [--info FILE] [--carrier FILE]...
  [--allow-rc] [--json]` preflights the release version contract from
  docs/RELEASING.md before a tag is cut: the info.rkt `version` (Racket form,
  e.g. `0.19`) and `release-version` (three-component SemVer, e.g. `0.19.0`)
  must be equivalent forms, CHANGELOG.md must carry the release, an optional
  tag must match `v<release-version>` (release candidates need `--allow-rc`),
  and every declared `--carrier` file must mention the release. It fails
  closed (exit 1) on any divergence so an inconsistent release cannot be
  tagged. Borrowed from rivet's `check-release-version` command.
- The package CI runs `check-release-version` as a pre-merge preflight, and
  the source release job re-checks it against the pushed tag, so version
  drift is caught on a pull request rather than only after a tag exists.
- `raco glaze verify-release-assets <manifest> <release-dir> <public-key>
  --base-url URL [--key-id ID] [--application-id ID] [--require TARGET]...
  [--json]` is an offline gate for the exact files about to be published
  under a signed update manifest. It authenticates the Ed25519 manifest,
  requires an immutable HTTPS base URL (GitHub feeds must pin a release tag,
  not `latest`), checks that a GitHub tag matches the signed version, and
  verifies every signed asset's filename safety, installer/extension match,
  presence as a regular file, size, and SHA-256, rejecting duplicate files
  and missing `--require platform:arch:installer` targets. It fails closed
  (exit 1) on any divergence so an inconsistent release cannot be published.
  Borrowed from rivet's `verify-release-assets` command; it complements
  `check-release-version` (version metadata before tagging versus real assets
  before publishing).
- The release-asset gate is covered by fixture tests plus an OpenSSL-gated
  end-to-end test in the package test suite; the required source-package
  inventory now covers the release-assets modules.

### Removed

- **BREAKING**: the 22 G3-S2 deprecated private-tier shims are gone from the
  legacy `glaze` facade (glaze#133). The one-release-cycle window introduced
  in 0.18.0 was scheduled to close in 0.19.0 but slipped; it closes now.
  Applications importing these names through `glaze` must switch to the
  canonical owners in the 0.18.0 migration table below (the
  `glaze/private` owners, or `glaze/dialogs` / `glaze/global-shortcut` /
  `glaze/tray/main` / `glaze/webview/main` for the platform-bound default
  instances and raw backend accessors). The reviewed layers are unchanged;
  `docs/api-stability.md` now carries the register as a permanent removal
  record, and the classification guard fails if any removed name flows
  through the facade again.

### Fixed

- Windows packaged apps no longer open with a console window and now show
  their own window icon (glaze#173). Two defects, both invisible to a
  shell-launched CI run: (1) a GUI process started from Explorer has no
  standard handles, and the first stdio use made the Racket runtime call
  `AllocConsole()`; the WebView backend then wrote one stderr line per
  resource request and per bridge message, so every install opened with a
  console window flooding `[glaze-win-webview]` output. `run-app` now runs
  with sink ports when no standard handles are attached (`glaze/private/
  win-stdio.rkt`; threads created inside inherit them), and the 13 hot-path
  lines are opt-in through `GLAZE_DEBUG=1` — error-path logs stay
  unconditional. (2) `do-init` registered `GlazeWebView` with null
  `hIcon`/`hIconSm`, so the title bar, Alt-Tab and the taskbar showed the
  blank default although the executable carried the right icon; the class
  now loads the executable's `APPLICATION` icon group for both sizes and
  warns once when the group is absent. The class name was a byte string
  handed to the `W` entry points, which registered a mojibake name that
  `FindWindow` could not match; it is UTF-16 now. Windows backend surface:
  `win:webview-hwnd` exposes the host HWND for checks. Regression checks:
  `scripts/webview-e2e.rkt` asserts the class icons on Windows;
  `scripts/windows-console-smoke.ps1` launches the packaged sample app
  through ShellExecute in `ci.yml` and fails on a `conhost`/`OpenConsole`
  child, with a `GLAZE_DEBUG=1` control run that must see one.

- `make-tray #:on-event` now actually fires (glaze#141). The Windows backend
  reports `'click` on left-button-up and `'double-click` on left-button
  double-click; the Linux backend reports `'click` on the AppIndicator
  `activate` signal. Handlers run on the tray's message-loop thread after
  the WindowProc returns, never inside the foreign callback, and a raising
  handler (menu action or event) is logged instead of killing the pump.
  macOS still opens its menu on click and reports no event.
- The Linux tray backend module can load again: `glaze/tray/tray-linux` used
  `maybe-bind` before defining it, so it failed on every Linux host and the
  dispatcher always fell back to the stub. Found by a packaged app on a
  hosted Linux runner; the native indicator path itself is still not
  exercised in CI.
- A package keeps the tray stub fallback. `raco glaze build` embedded the
  platform tray backend but not `glaze/tray/tray-stub`, which the dispatcher
  loads whenever that backend's `make-tray` raises; in a packaged app the
  fallback was a "collection not found" and the app exited at startup.

- The Windows tray message loop no longer dies on its first message. It read
  the peeked `MSG` through an accessor that rejected the untagged pointer,
  and the error handler then blocked forever; the loop also peeked the
  thread-wide queue, so one tray's `WM_QUIT` / `PostQuitMessage` stopped the
  next tray created in the same process (all Racket threads share one OS
  thread and one message queue). The loop now peeks with its own `hwnd`
  filter, watches a per-tray open flag instead of `PostQuitMessage`, and
  reports a stopped loop on stderr.

- The Windows tray icon is re-added after Explorer restarts
  (`TaskbarCreated`). The tray window is now a hidden top-level window;
  message-only windows never receive broadcast messages.

- Linux Now Playing answers external D-Bus calls again (glaze#157). Two
  independent faults, one for calls that never arrived and one for calls
  that arrived and then crashed:
  - `g_dbus_connection_register_object` dispatches its vtable on the
    thread-default main context of the *registering* thread, but registration
    ran under the global default context while the backend only pumped its
    private connection context. Registration (and name ownership) now runs
    under the backend's own context, and the backend pump no longer stands
    down while a webview pump is live.
  - The vtable callbacks were built with `cast` to `_fpointer`. On Racket
    9.0/9.3 CS such a callback worked until the next garbage collection and
    then dispatched into corrupt memory (`add1` given a box, or an invalid
    memory reference); under GC pressure it failed on every run. They are now
    built with `function-ptr`, like every other platform backend, and kept
    alive by their module-level definitions.
  A callback error is recorded and printed by the pump instead of escaping
  the foreign frame. `diagnostics` reports `thread-default-now`, the Linux CI
  test asserts an external `Properties.Get` reply and an incoming `Pause`
  instead of skipping them, and the unused
  `glaze/private/main-context-registry` is removed.

- Windows `webview-capture!` no longer saves vertically mirrored PNGs
  (glaze#140). `GetDIBits` was asked for a top-down DIB (negative
  `biHeight`) while the BMP file was written with a positive height, which
  declares bottom-up storage — so every row was read back upside-down. The
  capture path moved out of the WebView2 backend into the private owner
  `glaze/private/windows-capture.rkt`: `top-down-bgra->bmp-bytes` is pure,
  stores the rows in BMP bottom-up order, and is covered by
  `glaze-test/windows-capture-test.rkt` on every platform. A failed
  `PrintWindow`/`GetDIBits` stage now returns `#f` with the reason logged
  instead of writing a blank image, GDI objects are released on every exit
  path, the temporary BMP is always removed, and PowerShell path literals
  are quoted safely.

- macOS dmg creation no longer fails with `hdiutil: create failed - No
  space left on device` on CI runners with ample free space: both the
  branded and plain hdiutil paths sized the image via `-srcfolder`, whose
  size estimation can dereference the staged `/Applications` symlink or
  reserve against purgeable-only free space. The image is now created
  empty with an explicit `-size` from `du -sk` of the staging dir (symlink
  safe), attached, and the staged contents copied into the mounted volume
  (the create-dmg approach), then converted to UDZO.
- Linux autoplay hatch no longer crashes webview creation with a
  `log!` contract violation (glaze#149): the hatch readback used
  `glaze/log`'s `log-info`, which requires a `glaze-logger`, with
  `(current-logger)` (a plain Racket logger). The readback now uses
  `racket/base` `log-message`, and the unused `glaze/log` require is
  gone. Upstream CI's webview e2e and acceptance steps now set
  `GLAZE_ALLOW_PROGRAMMATIC_PLAYBACK=1` so the hatch path is exercised
  on every platform instead of only in product acceptance runs.

- Linux autoplay acceptance hatch now actually allows audible synthetic
  playback (glaze#147): `WebKitWebsitePolicies:autoplay` defaults to
  `ALLOW_WITHOUT_SOUND` and overrides the settings gesture flag (WebKit
  bug 167132), so `media-playback-requires-user-gesture = false` alone
  still rejected unmuted `play()` with `NotAllowedError`. The hatch now
  also applies per-view website policies with `WEBKIT_AUTOPLAY_ALLOW`
  (value 0 per the WebKitGTK reference) and logs the gesture-gate
  readback while active. Muted playback was unaffected; the WebKitGTK
  MediaSession->MPRIS bridge appears to surface only audible playback,
  so this is also expected to unblock OS-level Now Playing evidence on
  Linux.
- Windows webview teardown no longer raises a spurious `CreateController
  failed: 0x80004004` (glaze#146): `close` and the WM_CLOSE path now call
  `ICoreWebView2Controller::Close` (vtable slot 24, verified against
  WebView2.h 1.0.2903.40) before destroying the parent HWND and pump briefly
  so teardown callbacks land while the window is marked closed; the
  controller callback treats E_ABORT as benign teardown once the window is
  closed instead of storing it as a fatal creation error. The race was
  latent on main and surfaced as a bridge-test flake on hosted windows
  runners (main-equivalent control run reproduced it without any hatch).

- `measure startup`'s launch-survival window is hardened with rivet's
  `launch-smoke` contract. Both child streams are now drained into bounded
  64 KiB captures: previously the pipes were never read, so an artifact that
  flooded stdout could block on a full pipe, never exit, and falsely pass as
  "survived". `sync/timeout` replaces the fixed sleep so an early exit is
  detected immediately, and the failure now carries the exit status plus
  captured stdout/stderr (truncation announced) and a hint when no interactive
  GUI session is detected (`gui-session-available?`: Windows SESSIONNAME,
  macOS console owner, Linux DISPLAY/WAYLAND_DISPLAY). Descendant-held pipes
  get a short drain grace before the read ends are closed. The Windows
  process-tree kill, `.app` unwrapping, and temp-dir working directory are
  unchanged. The pure capture/session core lives in
  `glaze/private/launch-smoke`.
- The compliance license audit now matches SPDX identifiers case-insensitively.
  Distribution metadata in the wild writes non-canonical case — the macOS Racket
  natipkg `racket-x86_64-macosx-4` declares `(Apache-2.0 OR MIT) AND
  (BSD-3-clause AND Apache-2.0)` with a lowercase `BSD-3-clause` — which the
  previous case-sensitive whitelist lookup classified as `unknown`, failing the
  audit closed on macOS (and the `acceptance` gate that embeds it). Case folding
  recognizes `BSD-3-clause`, `apache-2.0`, `mit` and similar variants without
  widening the gate: rejected and genuinely unknown identifiers stay rejected /
  unknown in any case. Linux and Windows were unaffected (their distribution
  license is `Apache-2.0 OR MIT`).
- Linux packaged installs no longer pin persisted window state inside the
  read-only payload (glaze#131). `default-window-state-path` used
  `(find-system-path 'pref-dir)`, which the `raco exe` launcher resolves
  into `<install>/bin/etc/` under `/usr/lib/<app>` (deb) or the AppImage
  mount, so the first state write died with EROFS on a plain install +
  launch. On Linux the state root now prefers `$XDG_CONFIG_HOME` and falls
  back to `$HOME/.config` — the same convention as `glaze/path`'s
  `config-dir` — so packaged and source runs agree on a user-writable
  location; Windows and macOS keep the historical `pref-dir`. The pure
  selector lives in `glaze/private/window-state-root` and is regression-
  tested on every CI platform. Note: Linux apps that enabled
  `#:window-state #t` under 0.19.0 or earlier read their saved geometry
  from the new location once (the old payload path was never writable on
  system installs, so nothing migrates).
- The package CI gains a zero-env cold-launch gate: it installs a deb whose
  app persists window state at startup, launches the installed
  `/usr/bin/<app>` with the masking XDG variables stripped, requires
  survival, and asserts the state file lands under `$HOME/.config` — the
  regression class that CI-provided env overrides previously hid
  (glaze#131).
- Both READMEs no longer document the unsigned `check-update` helper and
  `run-app #:check-update`, which 0.19.0 removed; the Update integrity and
  Security sections now describe the application-owned signed
  `fetch-update-manifest` flow.
- Generated-client errors now carry the bridge error code on both
  transports. The HTTP adapter's `glaze.call` threw a bare `Error` with the
  response text, while the native adapter and `glaze.invoke` attached
  `e.code` — app code branching on `e.code` silently misbehaved on HTTP.
  HTTP-route 400 responses for typed argument violations now include an
  additive `code` field (`"invalid-args"`) alongside the historical `error`
  string, and the generated client attaches `e.code` from either shape.

### Added

- A generated-client surface guard (`glaze-test/client-surface-test.rkt`):
  the `api.js` entry set and the `api.d.ts` declaration set served by both
  transports must equal the live route surface (typed routes declared,
  untyped routes JS-only), and the two transports must agree — the
  freshness discipline behind rivet's `generate --check`, adapted to
  glaze's runtime-generated clients.
- A packaged typed invoke / SSE acceptance gate: `scripts/coldsmoke` drives
  a typed invoke, a typed invalid-args rejection, and an SSE round trip
  through the real bridge of the installed app; the page confirms each
  fact, the app writes a JSON acceptance report and quits, and the package
  CI asserts the report — a miniature executable acceptance manifest in
  the spirit of rivet's `rivet-acceptance.rktd`.

## [0.19.0] - 2026-11-12

### Removed

- **BREAKING**: the unsigned lightweight update path is gone. `glaze/update`
  no longer provides `check-update`, and `run-app` no longer accepts
  `#:check-update`; the bare-JSON manifest parse (no signature verification,
  errors swallowed to `#f`) was attack surface without a user — every shipped
  host rides the Ed25519-signed `fetch-update-manifest` path, which keeps its
  `verify-signed-manifest` gate, bounded redirects, and digest checks. The
  shared transport (user agent, bounded input, redirect policy) stays; the
  semver helpers (`newer-version?` and friends) stay exported for hosts that
  build their own signed checker. Docs, the API-stability classification,
  and the showcase route dropped the path with it.

### Fixed

- The Chinese README now carries the two sections that had silently drifted
  away from the English original: Repository Structure and App Platform
  APIs, restoring full bilingual parity on a public user path. The release
  badge switched to the dynamic GitHub release badge in both languages so a
  version bump no longer requires editing two READMEs.

- The Scribble manual's CLI command list no longer lags the shipped CLI: it
  now mirrors every command in `glaze-cli/cli.rkt`'s dispatch table
  (adding `measure`, `install`, `updater-keygen`, `update-sign`,
  `update-verify`, `manifest-sign`, `manifest-verify`), and the manual gains
  a stable `glaze` anchor, a facade note about the 0.18.0 deprecation shims,
  the architecture diagram, the stable `glaze/core` facade section, signing,
  semver, assets, FFI discovery, and WebView startup failure feedback
  sections, an export index, and Further reading.

- The agent-native workflow document now covers the 0.18.0 additions:
  `build`'s schema-status warning, `measure`'s budget enforcement, the
  exit-code contract, and the unattended verification examples
  (`agent-verify.rkt`, `taskboard/`). The getting-started tutorial
  (English and Chinese) gained the post-build `measure` step, the
  signing/update pipeline pointers, and the taskboard example reference.
  `examples/README.md` is now English-first with the Chinese table retained.

- `glaze/public/` stays in the tree, and the reason is now written down:
  `glaze/private/public-assets.rkt` declares it with `define-runtime-path`
  so `raco distribute` copies it next to every packaged executable —
  removing the placeholder directory breaks `raco glaze build` (caught by
  the Desktop Architectures job). CI now also asserts the rendered manual
  produces a real `glaze/index.html`.

- macOS hardened-runtime signatures now always carry
  `com.apple.security.cs.allow-jit`. The embedded Racket engine compiles to
  native code at runtime through MAP_JIT, which hardened runtime only allows
  with that entitlement; without it the first dynamic compilation kills the
  packaged app with SIGTRAP (verified on macOS arm64). Development builds
  never hit this because glaze skips hardened runtime for ad-hoc identities.
  The key is merged into user-supplied `#:entitlements` rather than
  replacing them, and ad-hoc builds keep their plain signatures.

- The bare `raco glaze build` form documented in the README quick start no
  longer crashes: deriving the application name from the project directory
  used `file-name-from-path` on `path-only` output, which can carry a
  trailing separator and makes that helper answer `#f`
  (`path->string: contract violation` on every bare build whose project
  layout hit the separator form; CI never saw it because every CI build
  passes `--name`). The derivation moved to
  `project-name-from-entry` in `glaze/private/build-entry` and is
  insensitive to the separator; a regression test pins the trailing
  form and the nested-entry semantics.

## [0.18.0] - 2026-11-06

### Added

- The tag release can sign and notarize its installers when the repository
  provides the documented Apple/Windows signing secrets. A
  `GLAZE_REQUIRE_SIGNED_INSTALLERS=1` repository variable makes the release
  fail before building if an identity is missing; the default remains an
  explicitly unsigned release.
- Add `examples/taskboard/`, a maintained product-level example: one typed
  route declaration for `tasks`/`tasksCreate`/`tasksToggle`/`tasksDelete`/
  `tasksClearDone`, a lazily opened `glaze/store` in the application data
  directory (overridable with `TASKBOARD_DATA_DIR`), SSE snapshot broadcasts,
  a no-build-step HTML/CSS/JS interface, a committed `glaze-schema.json`,
  `verify.rkt` for native-window acceptance, and three test layers (pure
  domain, store persistence, live routes with authentication and 400 paths).
  CI runs the example's tests, schema check, native verify and build on
  Windows, macOS and Linux.
- Add a repository security policy (`SECURITY.md`): private vulnerability
  reporting, the supported-version window, the trusted-backend/untrusted-page
  trust model, security-sensitive owner modules and out-of-scope components.
  Both READMEs, `docs/USING.md`/`docs/USING.zh-CN.md` and `CONTRIBUTING.md`
  now point suspected vulnerabilities at that private route instead of a
  public issue.
- Document how Glaze is tested and what it does not yet cover. Both READMEs
  gain "Testing" and "Honest gaps" sections: framework suite, real-window e2e,
  the CI package job, generated-project `verify`, and the bounded Linux/macOS/
  WebView2, installer-toolchain, accessibility/IME and pre-1.0 API limits.
- Add six application-facing owners to the documentation map:
  `docs/ci.md` (+ `ci.zh-CN.md`) records the consumer CI gates, runner
  requirements and evidence rules; `docs/diagnostics.md` maps startup, schema,
  verification, packaging and update symptoms to causes; `docs/product-acceptance.md`
  defines the scenario record and evidence levels for a packaged app;
  `docs/production-signing.md` covers OS/update/Permit trust domains,
  notarization, CI key handling and verification; `docs/release-and-updates.md`
  owns release identity, channels, rollout, signed manifests, rollback and the
  N→N+1 evidence per installation shape; and `docs/fuzzing.md` records the GLZ1
  fuzz targets, invariant, seeded corpus and limits.
- Add `docs/runtime-limits.md`: the current request-body, invoke-timeout,
  redirect, outbound HTTP, update, shell, SQLite, logging, store and filesystem
  defaults, with the keyword or configuration that changes each.
- Support native Windows ARM64 builds. Glaze now ships
  `glaze/native/win-arm64/WebView2Loader.dll` (Microsoft.Web.WebView2
  1.0.4314.35, SHA-256 recorded beside it) and selects `win-x64` or
  `win-arm64` from the Racket process architecture in both the runtime
  backend and `build` staging. Previously a native arm64 Racket process
  would try to load the x64 DLL and fail; the x64 build under emulation is
  unchanged.

### Fixed

- AppImage `AppRun` now resolves the payload through `$APPDIR` instead of
  hard-coding `/usr/lib`. The previous wrapper executed the host's files (or
  nothing) when the AppImage was mounted, so the packaged app could not launch
  from its own bundle.
- `make-replace-install-plan` now replaces a directory as well as a file, so a
  macOS `.app` or a self-contained tree can be updated through the same atomic
  staging/backup/rollback plan. A failure before the swap leaves the installed
  target untouched, and a restart failure restores the previous tree.
- `raco glaze measure startup` forwarded `--seconds` and `--artifact` through
  `apply`, which raised "procedure does not accept keyword arguments" before
  launching anything; the command now calls `measure-startup` with keyword
  arguments directly.
- `raco glaze measure` treats a macOS `.app` as one artifact: directory
  entries are listed, `size` reports their recursive byte count, and
  `startup` selects the bundle. Previously `size` silently ignored the app
  and `startup` failed with "no packaged artifacts".
- Rebuilding a macOS application into an existing `dist/` replaces the
  previous `.app` instead of failing because the rename destination exists.
- Verify update manifests and artifacts without the OpenSSL 3 CLI. `verify-bytes`
  and `public-key-fingerprint` now parse the PEM or 44-byte DER Ed25519
  SubjectPublicKeyInfo directly and verify with the pure Racket `ed25519`
  package, so an installed application needs no developer toolchain to check
  its own updates. Signing, key generation, and encrypted private keys still
  use the OpenSSL 3 CLI.

- Generate `api.d.ts` under the namespace the runtime actually creates:
  `declare namespace glaze.api { function ... }`. The generator emitted
  top-level `declare function glaze.<name>` declarations, so TypeScript
  consumers were told to call a binding that does not exist while the real
  `glaze.api.<name>` call was rejected by the type checker.
- Document `glaze/window-state` in the manual (its structs and helpers were
  linked through `@racketmodname` without a `@defmodule`, producing an
  undefined-tag warning in every docs build).
- Correct the API-token wording in both READMEs: `run-app` token-protects the
  HTTP adapter by default (`#:api-token #t`); `#:api-token #f` is an explicit
  opt-out and cannot be combined with `#:capability`. The previous text said
  a token was generated only when a capability was active.
- Add the missing "Application schema contract" and "Update integrity"
  sections to `README.zh-CN.md` so the Chinese guide matches the English one.

### Changed

- G3-S2 internalized the 22 private-tier reviewed-layer exports
  (docs/api-stability.md): the 1.0 reviewed layers
  (`glaze/window`, `glaze/services`, `glaze/distribution`) no longer
  re-export them. Each name moved behind a `glaze/private` owner (or its
  raw backend owner module for the struct accessors and platform-bound
  default instances), and the legacy `glaze` facade keeps re-exporting
  every name for one release cycle as a deprecated shim — removal is
  scheduled for 0.19.0. Applications importing `glaze` keep working
  unchanged; applications importing the reviewed layers that touch one of
  these names must migrate to the canonical owner now. Mechanical
  migration table:

  | Export | Left layer | Canonical owner (0.18.0) | Facade shim removed |
  |---|---|---|---|
  | `copy-template` | `glaze/distribution` | `glaze/private/public-assets` | 0.19.0 |
  | `default-dialog-backend` | `glaze/services` | `glaze/dialogs` (platform binding) | 0.19.0 |
  | `default-hotkey-backend` | `glaze/services` | `glaze/global-shortcut` (platform binding) | 0.19.0 |
  | `dialog-backend?` | `glaze/services` | `glaze/private/dialog-backend` | 0.19.0 |
  | `embedded-public-dir` | `glaze/distribution` | `glaze/private/public-assets` | 0.19.0 |
  | `ensure-public-dir` | `glaze/distribution` | `glaze/private/public-assets` | 0.19.0 |
  | `hotkey-backend?` | `glaze/services` | `glaze/private/hotkey-backend` | 0.19.0 |
  | `id-allocator-clear!` | `glaze/services` | `glaze/private/id-allocator` | 0.19.0 |
  | `id-allocator-lookup` | `glaze/services` | `glaze/private/id-allocator` | 0.19.0 |
  | `id-allocator-next!` | `glaze/services` | `glaze/private/id-allocator` | 0.19.0 |
  | `id-allocator-register!` | `glaze/services` | `glaze/private/id-allocator` | 0.19.0 |
  | `make-dialog-backend` | `glaze/services` | `glaze/private/dialog-backend` | 0.19.0 |
  | `make-hotkey-backend` | `glaze/services` | `glaze/private/hotkey-backend` | 0.19.0 |
  | `make-id-allocator` | `glaze/services` | `glaze/private/id-allocator` | 0.19.0 |
  | `public-dir-relative?` | `glaze/distribution` | `glaze/private/public-assets` | 0.19.0 |
  | `tray-backend` | `glaze/services` | `glaze/tray/main` (raw backend accessor) | 0.19.0 |
  | `tray-handle` | `glaze/services` | `glaze/tray/main` (raw backend accessor) | 0.19.0 |
  | `webview-backend` | `glaze/window` | `glaze/webview/main` (raw backend accessor) | 0.19.0 |
  | `webview-handle` | `glaze/window` | `glaze/webview/main` (raw backend accessor) | 0.19.0 |
  | `win-filter-string` | `glaze/services` | `glaze/private/win32-strings` | 0.19.0 |
  | `wstr` | `glaze/services` | `glaze/private/win32-strings` | 0.19.0 |
  | `wstr-parts` | `glaze/services` | `glaze/private/win32-strings` | 0.19.0 |

- The exact source-package release smoke now loads every supported public
  module (`glaze`, `glaze/core`, the four reviewed layers, and
  `glaze/experimental`) from an isolated install of the release artifact.
- `raco glaze measure size [--budget <file>]` and
  `raco glaze measure startup` report what packaged apps weigh and whether
  they boot, with JSON budget gates (first matching glob wins, violations
  exit nonzero). `scripts/measure-baseline.rkt` records the framework
  performance baseline (transport startup, invoke and stream throughput,
  double-burst heap probe) as schema-versioned JSON; numbers are
  informational — no runner-variance pass/fail thresholds
  (docs/benchmarks.md). CI records per-platform baselines and sample-app
  sizes; the release workflow inventories the exact source package and
  gates showcase installer sizes against a budget file.
- The WebView e2e suite now covers the full native-host conformance
  matrix (typed invoke, stream, cancel, events, per-window capability
  denial, navigation/serving policy, deterministic teardown) and runs it
  unchanged on all three platforms in CI.

### Fixed

- Native event delivery dropped every event on all three platforms: the
  transport shipped a bare `(seq name data)` tuple while the page client
  treats `__glz1Events` input as a batch of tuples, so the name lookup
  never matched and events vanished silently. Events now ship as a
  one-element batch through both carriers (a JSON-encoded string for
  evaluateJavaScript-style hosts, a `glz`-enveloped `events` field for
  WebView2's `PostWebMessageAsJson`), with the client message branch to
  route it.
- Closing a native-transport window whose transport carries an event bus
  aborted the process on macOS and Linux: the window-close callback ran
  the transport shutdown on the pump / main-loop thread, which cannot
  block on the shutdown owner's thread joins. The close path now removes
  the native wiring and defers the shutdown to its own thread.

### Release notes

- The 0.18.0 macOS dmg and Windows MSI/NSIS are **unsigned** unless the
  release signing secrets are configured. Linux artifacts carry SHA-256
  checksums. Do not describe this release as signed or notarized.

## [0.17.0] - 2026-10-23

### Added

- Extend the family boundary to Commerce: online payment orchestration and
  credential delivery stay optional product/service concerns and never become
  Glaze dependencies or framework routes.
- Commercial installer experience for `raco glaze build --installer`. The
  macOS DMG switches to the branded drag-to-install layout when the project
  passes `--dmg-background`: the volume stages the bundle next to an
  `/Applications` symlink, a read/write image is attached, Finder is
  scripted to size the 660x400 window, set the background, and place both
  icons, and the styled volume converts back to the compressed image. The
  Windows MSI authors the stock install-dir wizard sequence (welcome,
  license agreement, install directory, progress, exit) through the UI
  extension with start-menu and desktop shortcuts, plus a launch-app
  checkbox on the finish page driven by the Util extension's WixShellExec;
  the license page shows `--installer-license` or renders the repository
  LICENSE text into RTF automatically, and `--installer-banner` /
  `--installer-dialog` replace the wizard artwork. The wix CLI resolves
  extensions only from its local cache, so the matching extension versions
  install on demand. Projects without the new options build exactly as
  before.
- Architecture governance foundation: a canonical documentation map,
  current-state architecture, API stability policy, active 1.0 gate plan,
  exact public-export checks, and an explicit agent-to-agent handoff rule.
- Application API release contracts: deterministic versioned GLZ1/Keel
  baselines, `raco glaze schema write/check --json`, machine-readable
  compatibility reasons, project schema status in inspect/doctor/build, and a
  scaffold that exports its route list without running the native application.
- CLI responsibility boundaries: the executable dispatcher now delegates to
  private modules for scaffold, native run/verify, build options,
  update signing, project metadata, and schema governance; boundary tests keep
  those command modules from depending back on CLI aggregators.
- Runtime and delivery foundations: HTTP trust policy, shared static-resource
  rules, one shared GLZ1 dispatch pipeline, native browser bootstrap/client
  generation, native response/event/stream framing with UTF-8-safe draining,
  build-entry generation, and platform installer metadata now have private
  owners and direct tests; public import paths and behavior remain compatible.
  HTTP no longer imports the native carrier aggregation module to obtain
  command semantics.
- Deterministic native transport shutdown: `native-transport-shutdown!`
  idempotently transitions the transport to stopped, rejects messages and
  stream registrations submitted afterwards, closes and clears every active
  stream port, and joins transport-owned stream writer threads before
  returning. Cancellation and shutdown share one serialized stop path, and a
  forced writer stop unwinds as a stop signal instead of printing an
  uncaught-break report. Delivery and application handler ownership are
  unchanged.
- A repository-local AI implementation contract gives ZCode and other agents a
  single-source work queue, file ownership rules, validation ladder, and stop
  conditions for architecture-sensitive changes.

### Changed

- Declare the `keel` dependency floor (`#:version "0.3.1"`): every family
  dependency now pins the lowest version the test suite actually covers, and
  floor bumps ship in the same changelog entry that raises the tested
  version.

### Removed

- Remove the retired winget publication workflow and its maintainer guide.
  Glaze release artifacts are distributed through GitHub Releases; the
  Windows runtime guidance may still recommend winget for installing
  Microsoft's WebView2 dependency.
- Remove the superseded 1.0 runtime RFC after its completed decisions moved to
  the current architecture and active gate plan. Code and tests now reference
  those canonical owners instead of a historical proposal.
- Removed the built-in RSA product-licensing module and the `raco glaze keygen` /
  `raco glaze license` commands. Product entitlement is deliberately outside
  Glaze's framework boundary; applications may compose with
  [Permit](https://github.com/turlamai-labs/permit) or another independent
  entitlement library instead of framework-owned business policy. Glaze does
  not depend on Permit.

## [0.16.0] - 2026-10-16

### Added

- Aggregation layer modules completing the 1.0 layout skeleton:
  `glaze/window`, `glaze/services`, `glaze/distribution`, `glaze/devtools`,
  and `glaze/experimental`. Every facade name is reachable through its
  layer, each layer's headline exports are CI-guarded, and `experimental`
  carries deeplink/autolaunch as explicitly unfrozen (graduation requires
  a release cycle unchanged under real product usage). `glaze` (main)
  keeps the full surface until the 1.0 narrowing.

### Fixed

- The package-catalog build service (drdr) treats any non-empty stderr as
  a failure; intentional negative-path output no longer leaks there. The
  handler-error reporter is silenced inside the negative-path suites,
  `make-glaze-logger` gained `#:stderr?` (default unchanged), every
  openssl invocation runs through a stream-capturing helper whose stderr
  detail rides the error message, and the CLI end-to-end test legs discard
  their progress output.
- The openssl capability floor for Ed25519 CLI signing is OpenSSL 3:
  pkeyutl cannot sign Ed25519 on 1.1.x at all (EVP rejects the key type),
  and 3.0 makes the algorithm available with the mandatory `-rawin` flag.
  The update-test signature leg gates on `openssl-available?`, and the
  glaze-cli dev/verify helpers fall back to the running Racket's own
  executable when PATH has no racket (package-build sandboxes).

## [0.15.0] - 2026-10-14

### Added

- GLZ1 streaming over the native channel: a handler answering
  `streaming-response`/`event-stream-response` delivers open/chunk/end
  frames with UTF-8-safe chunk boundaries; every frame travels in both
  carriers (js snippet and WebView2 JSON); mid-stream cancellation closes
  the stream's pipe through the cancel op. The page client gains
  `glaze.invokeStream` (per-chunk `onDelta`, AbortSignal support, no
  timeout — streams settle when the writer finishes).
- `run-app #:transport 'native` ships on all three platforms — the
  macOS-only gate is gone (the native e2e segment runs in CI on all).
- A Native Transport documentation chapter (the module previously had
  none) and a GLZ1 streaming section; `run-app` documents
  `#:transport`.

### Fixed

- The macOS pump thread runs the main run loop, so WebKit callbacks
  reenter Racket on the pump thread's FFI stack, where a yielding
  scheduler operation (an `async-channel-put` racing the dispatcher) is
  fatal — "attempt to deschedule the current thread in atomic mode"
  killed the process under a real app's invoke burst. Script-message
  callbacks and scheme-resource serving now stash their work on boxes the
  pump loop drains from full Racket context, and the pump loop reports
  instead of dying silently.
- The native event loop no longer dies on a non-serializable event
  payload (reported and skipped), and the HTTP SSE endpoint closes that
  connection instead of escaping into the server's exception path.
- `app-state` event payloads carry the lifecycle state as a string; a
  symbol is not a jsexpr and poisoned every subscriber's first delivery.

### Added

- `glaze/core`: the stable facade — the 48 entry points real apps touch
  daily (app lifecycle, define-api-routes/GET/POST/PUT/DELETE, webview
  windows, events, logging, storage, paths, capabilities, dialogs, system
  info, dev server, typed declarations). `glaze` (main) remains the full
  surface; `glaze/core` is the reviewed, guard-tested contract that stays
  stable at 1.0. A core-face guard test fails CI on accidental widening.
- Typed command declarations (`glaze/types` + route `schema`): declare
  parameters and results with typed descriptors (`Int64`, `String`,
  `(glist Item)`, grecords/genums) in route declarations — the same
  expression types the parameter and validates it. Both transports validate
  handler results against the declared type (violations answer typed
  internal errors; args violate as invalid-args), `/glaze/hello` carries
  real keel types and named records, and `/glaze/api.d.ts` serves generated
  TypeScript declarations (`export interface Item`, typed command
  signatures) on every transport.
- `glaze/schema-compat`: compatibility baseline for declared schemas —
  command add/remove, parameter add/remove/type-change, and result-type
  change are classified as compatible or breaking.
- Windows and Linux native-transport ports (`run-app #:transport 'native`
  now works on all three platforms): WebView2 carries GLZ1 envelopes
  through `window.chrome.webview` and serves `glaze://app/*` via
  `AddWebResourceRequestedFilter` with responses built through
  `CreateWebResourceResponse`; WebKitGTK shares WKWebView's
  message-handler JS API and registers the scheme on the default web
  context, dispatching per requesting webview. The cross-platform e2e
  script runs the full native round trip in a real window on all three.
- Per-window capability on the native transport: every window is its own
  identity — `open-app-window #:capability` mints a dedicated transport
  with exactly that authority, so grants attach to the window instead of a
  shared origin.
- macOS vertical slice of the native host transport
  (`docs/architecture-1.0.md`, part of #53): with
  `run-app #:transport 'native`, the page loads from the controlled
  `glaze://app/` scheme instead of a loopback port and calls the backend
  through the WebView's native GLZ1 message handler — the web content never
  touches a TCP socket. `#:api-token` is meaningless in this mode (the
  message handler is the trust boundary); `#:capability` authorities still
  gate routes, and the event bus is delivered as sequenced batches through
  `window.__glz1Events`.
- The scheme handler serves frontend resources with the same containment,
  SPA fallback, and MIME rules as the HTTP adapter, plus a native variant of
  `/glaze/api.js` (same generated route entries, bindings over the message
  handler), so existing app HTML works unchanged in native mode.
- `glaze/native-transport`: the transport-neutral GLZ1 dispatch core
  (`dispatch-bridge` / `dispatch-invoke`), shared static resource serving,
  and the native page bindings; `start-native-transport` +
  `native-transport-message!` + `native-transport-set-deliver!` are the
  host-side integration points for the remaining platform ports.

### Changed

- The GLZ1 invoke pipeline and the generated-client route entries moved
  from `glaze/server.rkt` into `glaze/bridge.rkt` /
  `glaze/native-transport.rkt` and are shared verbatim by the HTTP
  development adapter and the native transport; HTTP behavior is unchanged.
- The macOS scheme handler answers with a bare media type plus a separate
  text encoding (`NSURLResponse`): a `; charset=` parameter inside
  `MIMEType:` makes WebKit commit the navigation but silently drop the
  response bytes — the page renders blank.

## [0.14.0] - 2026-10-14

### Added

- Native host transport on all three platforms (`run-app #:transport 'native`):
  the page loads from the controlled `glaze://app/` scheme (macOS/Linux) or
  `http://glaze.localhost/` (Windows) and calls the backend through the
  WebView's GLZ1 message handler — the web content never touches a TCP port.
  The loopback HTTP server remains as the development adapter.
- Per-window capability on the native transport (`open-app-window
  #:capability`).
- Typed command declarations (`glaze/types`): typed descriptors in route
  declarations drive wire validation on both transports; `/glaze/hello`
  carries real keel types; `/glaze/api.d.ts` serves generated TypeScript.
- `glaze/core`: the curated 48-entry stable facade with a CI face-drift
  guard.
- `glaze/schema-compat`: compatibility baseline for declared schemas.
- 1.0-gate slices: GLZ1 protocol fuzzing (11.5k hostile inputs/run),
  resource-leak soak, Racket 9.0 minimum-version matrix on all platforms.

### Fixed

- `parse-invoke-envelope` used `hash-eq?`, whose `hash?` contract let a
  hostile non-hash escape as a raw contract violation instead of the typed
  `bad-envelope` error.
- macOS WKURLSchemeHandler responses: `NSURLResponse MIMEType:` with a
  `; charset=` parameter made WebKit drop the response bytes silently.
- Windows: WebView2 event handlers needed a real QueryInterface and
  `AddScriptToExecuteOnDocumentCreated` takes a nullable completion handler;
  top-level navigation to custom schemes is refused (page loads from
  `http://glaze.localhost/` instead).

## [0.13.1] - 2026-10-12

### Fixed

- Enforce every application state change through Keel's lifecycle transition
  table. State changes and notifications are serialized, and a quit racing the
  `ready` to `running` handoff can no longer be overwritten by startup.
- Let handlers finish after an invoke timeout without blocking forever while
  publishing an abandoned result.
- Give overloaded routes stable, unique Keel command names in
  `/glaze/hello`; GET and POST routes sharing a generated client name no
  longer make schema construction fail.
- Build GLZ1 errors through Keel's checked structured-error constructor and
  emit JSON `null`, rather than `false`, when error data is absent.
- Cover accepted cancellation with the `cancelled` terminal outcome and add a
  headless regression test for lifecycle quit/startup races.

### Changed

- Resolve the declared `keel` dependency from the Racket package catalog.

## [0.13.0] - 2026-10-11

### Added

- **keel integration** — glaze is the first consumer of
  [keel](https://github.com/turlamai-labs/keel), the transport-neutral
  application contract shared with Rivet:
  - the app lifecycle state machine validates every transition against
    keel's lifecycle contract; every exit (startup and on-ready failures
    included) now goes through `stopping` before `stopped`;
  - every GLZ1 invoke response carries a terminal `outcome` —
    `succeeded` / `failed` / `cancelled` / `timed-out` (keel's request
    vocabulary); the error object is keel-shaped (kebab-case code,
    message, data);
  - `/glaze/hello` now includes a keel `app-schema` rendering of the route
    surface (commands with parameters, result type, error codes) beside
    the raw route list, so frontends and tools can consume the
    transport-neutral description.

### Changed

- The GLZ1 error code `timeout` is renamed to `timed-out` to match keel's
  request-outcome vocabulary (0.x window; the `timeout_ms` envelope field
  is unchanged).
- `keel` is a declared dependency, resolved from the Racket package catalog.

## [0.12.0] - 2026-10-10

### Added

- **GLZ1 bridge protocol** (`glaze/bridge`), the first slice of the 1.0
  runtime kernel (docs/architecture-1.0.md, and the working proposal for
  the shared core in turlamai-labs/rivet#196):
  - `GET /glaze/hello` — protocol version + route manifest, so a frontend
    that disagrees with the backend fails at connect time;
  - `POST /glaze/invoke` — a versioned request envelope
    (`{glz, id, path, method?, args?, timeout_ms?}`) around any registered
    route: same tokens, capability checks, path params, and streaming as
    plain fetch, plus a request id, a closed typed-error taxonomy
    (`bad-envelope`, `unknown-command`, `method-not-allowed`,
    `invalid-args`, `capability-denied`, `timeout`, `cancelled`,
    `internal`, ...), an optional server-side timeout, and cooperative
    cancellation (`POST /glaze/cancel` + `bridge-cancel-event` /
    `bridge-cancelled?` for handlers; the timeout abandons the waiter even
    when a handler cannot be interrupted);
  - generated `glaze.hello()` / `glaze.invoke()` / `glaze.cancel()` client
    helpers in api.js.
- **App lifecycle state machine** (`glaze/app`): `starting → ready →
  running → stopping → stopped` over a per-app custodian — background
  threads (update checks) are reaped deterministically at quit. State
  transitions broadcast `app-state` on the event bus.
- **Multi-window / tray-resident apps**: `open-app-window` attaches a
  window to the running app; `#:quit-on-last-window? #f` keeps a
  tray-resident app alive after its last window closes until
  `app-quit!`; `current-app`, `app-state`, `app-id`, `app-quit!` exported.
- **Event sequence numbers**: bus payloads are now `(list seq name data)`
  and the SSE endpoint writes the seq as the standard SSE `id:` line, so
  consumers can detect that the overflow policy dropped events (gap in
  the sequence) and resync.

### Changed

- `bus-wait` returns `(list seq name data)` instead of
  `(list name data)`; SSE frames carry an `id:` line. Consumers that parse
  frames manually skip unknown lines (standard SSE behavior); direct bus
  consumers read the seq as the first element.

## [0.11.1] - 2026-10-10

### Security

- Fix an arbitrary-file-read in static file serving: percent-encoded `..`
  segments (`/%2e%2e/secret.txt`) escaped `#:public-dir` and a raw `../` in
  the request line crashed the connection thread. All path segments that are
  not plain strings are rejected before touching the filesystem, and every
  file served is verified to sit inside the public dir after full symlink
  resolution (so a symlink inside `public/` cannot smuggle a path outside).
- The bridge (API routes + event stream) now rejects cross-site requests: a
  foreign `Origin` header or a `Sec-Fetch-Site` other than `same-origin` /
  `none` answers 403. This stops other web pages from driving the local API
  with simple cross-origin POSTs; curl-style programmatic clients send
  neither header and are unaffected.
- `run-app` now generates an API token by default (`#:api-token #t`): the
  embedded WebView receives it through the one-time bootstrap URL as before,
  while the loopback API stops being an open target for every local process.
  Pass `#:api-token #f` explicitly to run an open bridge.
- Add a request-body limit (`#:max-body-size`, default 8 MiB) with a 413
  response; oversized uploads can no longer make the server buffer
  unbounded data.
- Handler exceptions no longer echo exception text in the 500 body
  (information leak); the full exception still reaches
  `current-glaze-error-reporter`.

### Fixed

- `run-app` lifecycle is exception-safe: a `#:on-ready` callback that raises
  now closes the window and stops the server before propagating (neither
  leaked before), and a raising `#:on-close` hook is reported through
  `#:on-error` while the close still completes — previously it could block
  `run-app` forever. Shutdown is once-only under concurrency.
- The SSE event bus no longer drops events silently on overflow: a full
  backlog now sacrifices the subscriber's oldest event for the new one, and
  drops are counted (`bus-dropped-count`) and reported through
  `current-event-drop-reporter` (throttled).
- Ed25519 update signing no longer depends on PATH luck: macOS ships
  `/usr/bin/openssl` as LibreSSL, which cannot sign Ed25519 and made the
  signing tests fail on stock macOS. The OpenSSL CLI is now chosen by
  capability — `GLAZE_OPENSSL` override, then a version probe of `openssl`
  on PATH (OpenSSL >= 1.1.1 only), then well-known Homebrew locations — and
  a missing CLI raises one actionable error. New `openssl-path` /
  `openssl-available?` exports.
- Generated JS client names are validated at startup: two routes mapping to
  one name (silent overwrite), or names that sanitize to nothing, fail with
  the offending routes listed. Segments are sanitized to identifier
  characters and digit-leading names get a `_` prefix. Routes sharing a
  path with different methods (GET + POST) now generate one dispatching
  function instead of silently overwriting each other.

### Added

- `docs/architecture-1.0.md`: the 1.0 runtime RFC (app state machine,
  GLZ1 bridge protocol, host model, module layering, Rivet shared-kernel
  plan, 1.0 gate).
- New `glaze-test/security-test.rkt` locking in the above: traversal,
  symlink escape, cross-site guard, body limit, 500 sanitization, client
  name validation, bus overflow accounting, and real-window lifecycle
  exception safety.

## [0.11.0] - 2026-10-10

### Added
- Package Linux apps as deb and rpm alongside AppImage, matching the Tauri
  bundler's format matrix. Every available format is built from one FHS
  staging tree (`/usr/lib/<app>` payload, `/usr/bin/<app>` wrapper,
  `.desktop` entry, hicolor icon); AppImage now gets a real populated
  AppDir instead of relying on one existing, and projects without an icon
  ship a valid generated placeholder PNG (pure Racket zlib/PNG encoder).
  CI builds and validates all three formats per run.

### Changed
- Tagged releases now ship the full native asset matrix: a macOS dmg and
  Linux deb/rpm/AppImage packages beside the source zip and Windows MSI,
  each with a SHA-256 checksum, and the publish job asserts the complete
  matrix exists before creating the release.

## [0.10.0] - 2026-10-09

### Added
- Add Tauri-style global shortcuts: system-wide hotkeys with
  `CmdOrCtrl+Shift+D` accelerators, capability-gated register, unregister,
  unregister-all, and is-registered routes with accelerator scopes
  (exact strings or explicit regexps, canonicalized on both sides), and
  `global-shortcut` SSE events on trigger. Native backends use Win32
  `RegisterHotKey` through a message-only window, Carbon
  `RegisterEventHotKey`, and X11 `XGrabKey`.
- Add structured logging: one logger with per-sink minimum levels, a
  rotating file sink (rotation instead of truncation), SSE `log` events,
  bounded in-memory history, and capability-gated frontend write/history
  routes. Frontend records are tagged with their source and capability so
  pages cannot forge backend log lines.
- Add capability-gated native dialog routes over the existing pickers:
  open (single/multiple/folder), save, message, and ask, with native
  message boxes on every platform and JSON filter specs. Open and save
  scopes pin the starting directory; the backend is injectable so tests
  and headless CI never open real dialogs.

### Fixed
- Stage `WebView2Loader.dll` into the packaged Windows distribution (and
  therefore every MSI harvested from it): the loader is FFI-loaded through
  an absolute package-tree path that `raco distribute` cannot trace, so
  packaged apps previously exited with `WebView2 backend unavailable` at
  startup. CI now asserts the staged copy on the Windows package job.

## [0.9.0] - 2026-10-09

### Fixed
- Follow absolute and relative HTTP redirects in legacy update checks, signed
  manifest fetches, and artifact downloads, with a ten-hop limit and no HTTPS
  downgrade for signed updates. This also removes a contract-violating OpenSSL
  probe that made HTTPS legacy checks silently fail on Racket 9.3.
- Drive the macOS AppKit event cycle with `nextEvent`, `sendEvent`, and
  `updateWindows` while continuing to service main-runloop sources. This fixes
  WKWebView pages that load and execute but remain visually white on macOS 26.
- Strengthen real-window CI with a high-entropy canvas capture so a committed
  page title cannot hide a missing first paint.

### Changed
- Harden Windows installers with configurable publisher and stable application
  identifiers, deterministic WiX upgrade codes, and complete NSIS silent
  install/uninstall metadata for Windows Apps & Features and winget.
- Publish a validated, self-contained Windows MSI and SHA-256 checksum beside
  the source archive for every tagged Glaze release.

### Added
- Add a complete signed update pipeline alongside the legacy notification
  helper: SemVer/channel selection, application and key-id pinning, staged
  rollout, bounded HTTPS downloads, SHA-256 and optional Ed25519 artifact
  verification, atomic portable replacement, install/restart callbacks, and
  failure rollback.
- Add `raco glaze manifest-sign` and `manifest-verify` so release automation
  can validate, sign, and verify the exact manifest consumed by applications.
- Add cross-platform window geometry and Tauri-style opt-in window-state
  persistence. Windows, macOS, and Linux now expose outer position, size, and
  maximized state; `run-app #:app-id ... #:window-state #t` restores it and
  clamps stale coordinates to the current virtual desktop.
- Add a Tauri-style runtime authority layer. Opt-in capabilities make API
  routes default-deny, bind authority to the WebView token, omit ungranted
  routes from the generated client, and support deny-first path and
  command/argument scopes.
- Add a capability-gated filesystem plugin with direct Racket procedures and
  generated frontend routes for text/base64 I/O, directories, metadata,
  existence checks, copy, move, and removal. Multi-path operations authorize
  both source and destination; writes use atomic same-directory replacement.
- Add a capability-gated shell/process plugin with direct execution, bounded
  stdout/stderr capture, environment and working-directory options, timeouts,
  and capability-owned background handles for stdin, status, and termination.
  Frontend environment names and working-directory roots are opt-in, and the
  retained process registry is bounded.
- Add a capability-gated persistent JSON store plugin with defaults,
  debounced auto-save, atomic writes, reload/reset/save/close lifecycle,
  deterministic enumeration, rooted paths, and optional SSE change events.
- Add capability-gated frontend routes for clipboard text, notifications,
  opening and revealing scoped paths, opening scoped URLs, and OS information.
  Clipboard read/write and hostname access are independently granted; URL
  scopes accept exact strings or explicit regular expressions.
- Add a Tauri-style path resolver for application, user, temporary,
  executable, and resource directories; portable/per-directory overrides;
  resource-root confinement; and capability-gated frontend path utilities.
- Add a capability-gated HTTP/HTTPS client with text/base64 bodies, bounded
  request and response sizes, total timeouts, controlled redirects, and
  generated frontend access. Every redirect is re-authorized; cross-origin
  redirects strip credentials and connection-managed headers are rejected.
- Add a capability-gated SQLite plugin with parameterized select/execute,
  load/close lifecycle, affected-row and insert-id results, JSON NULL and
  base64 BLOB conversion, confined database paths, bounded results and
  capability-owned connection caching.

## [0.8.0] - 2026-09-30

### Changed
- Require Racket 9.0+ with the CS runtime (`base #:version "9.0"`). The BC
  engine and pre-9.0 releases are no longer supported or tested.

### Added
- Make new projects agent-native with a generated `AGENTS.md`, a native UI
  `verify.rkt`, `raco glaze inspect --json`, and `raco glaze verify`.
- Extend `raco glaze doctor` with machine-readable JSON and native WebView
  readiness diagnostics while retaining its human-readable package repair flow.

### Fixed
- Make `examples/agent-verify.rkt` return nonzero when native verification is
  unavailable or any assertion fails, so automation cannot report a false pass.

## [0.7.0] - 2026-09-29

### Added
- Add `glaze/signing` and `raco glaze updater-keygen`, `update-sign`, and
  `update-verify` for Ed25519-signed update artifacts. Private keys may be
  password-encrypted, the installed application can pin the public key, and
  signatures cover the artifact's SHA-256 digest without loading it in memory.

### Fixed
- Build the Scribble reference manual in CI and group modules that share a
  manual section, eliminating duplicate exporting-library warnings during
  package-catalog documentation builds.
- **`raco glaze license sign --machine-id <id>` produced licenses that
  could never verify**: sign stored the given raw machine identifier
  verbatim while validate compares against the `(machine-id)` digest, so
  every CLI-signed machine-bound license failed with reason "machine".
  Sign now normalizes the value (raw id hashed; a 64-hex digest passes
  through); `sha256-hex` is exported from `glaze/license` for this.
- **`#:check-update` stalled app startup**: run-app performed the update
  check synchronously before opening the window, so a slow or blocked
  network held first paint for the manifest timeout (seconds). The check
  now runs in a background thread; the `'update-available` broadcast
  contract is unchanged.
- **Linux tray aborted standalone processes**: `tray-linux` never called
  `gtk_init` — inside a webview app the window backend had already done it,
  but tray-only processes (and `raco test glaze-test/` on a Linux desktop)
  aborted inside appindicator with "Can't create a GtkStyleContext without
  a display connection". `make-tray` now initializes GTK once per process.
- **Linux WebView backend broke the packaged app at the first
  `open-window`**: `webview-linux` implements the full backend contract but
  its `provide` list was missing `focus!`, `set-menu!`, and `closed?` — the
  dispatcher `dynamic-require`s all 13 names, so every Linux app died with
  "name is not provided" the moment a window opened (headless CI never
  exercises the dispatch path). The backend-contract test now asserts the
  current platform's backend provides all 13 dispatcher names.
- **Packaged apps shipped without the platform backend modules**: the
  webview/sys/tray schedulers pick their backend via `dynamic-require` at
  runtime, which `raco exe`'s static walk cannot see. `build-app`
  (`raco glaze build`) now embeds the current platform's backends
  explicitly (`++lib`), and exports `platform-backend-modules` for scripts
  that call `raco exe` directly. Symptom before: the app started and every
  headless check passed, then the first native window (or alarm
  notification) died with "collection not found:
  glaze/webview/webview-linux" — found while packaging gPTP Studio v1.0.0.
- **`glaze/ffi-discovery`** (new): shared foreign-library discovery,
  replacing the three copy-pasted `try-ffi-lib` implementations in the
  webview/sys/tray Linux backends. It takes multi-soname candidates — the
  single-suffix trap (libpcap.so.1 on Fedora/Arch vs libpcap.so.0.8 on
  Debian/Ubuntu) is exactly what crashed gPTP Studio v1.0.0 at startup on
  Ubuntu — never raises, and reports failures through `ffi-lib-reason` so a
  missing native dependency is a reportable capability instead of a startup
  crash.

## [0.6.0] - 2026-09-15

### Added
- **Code signing & notarization** in `raco glaze build` / `build-app`:
  `--sign` drives `codesign` (macOS identity, `-` = ad-hoc) or `signtool`
  (Windows SHA-1 thumbprint or subject, RFC-3161 timestamped by default);
  `--entitlements`, `--no-hardened-runtime`, `--timestamp-url`,
  `--notarize <profile>` (notarytool submit + stapler) complete the
  pipeline. Signing failures abort the build; a missing toolchain degrades
  with a loud warning. macOS now assembles a canonical `.app` bundle
  (Contents/MacOS + lib + Info.plist + PkgInfo) from `raco distribute`'s
  flat output, so signing, dmg, and version metadata always have a bundle
  to work with; nested code is signed before the bundle itself (one
  `--deep` pass produces Team-ID-mismatched signatures on Apple Silicon),
  and the hardened-runtime option is skipped under an ad-hoc identity
  (its library validation would reject the app's own framework).
- **Licensing (`glaze/license`)**: offline RSA-2048/SHA-256 license files —
  `issue-license` / `validate-license` / `license-valid?` with stable
  failure reasons (`signature`, `expired`, `machine`, `product`, ...),
  `(machine-id)` machine binding (digest of IOPlatformUUID /
  /etc/machine-id / MachineGuid), and expiry math (`days-until-expiry`).
  Signatures are computed by the system `openssl` CLI — no crypto package.
  CLI: `raco glaze keygen`, `raco glaze license sign|verify`.
- **Update integrity**: update manifests may carry a `"sha256"` field
  (passed through by `check-update`); new `verify-file-sha256` checks a
  downloaded artifact before the app swaps it in.
- `build-app`/`build` gained `#:version` — stamped into the macOS
  Info.plist (`CFBundleShortVersionString` / `CFBundleVersion`) and the
  WiX MSI `ProductVersion`.
- `raco distribute` hardening: the read-only launcher `raco exe` emits no
  longer breaks `distribute`'s segment patching (EACCES on Racket 9.3).

### Changed
- macOS packaged apps resolve their `public/` directory from
  `Contents/Resources/public` (the generated entry checks the exe dir,
  then `../Resources`).

## [0.5.0] - 2026-09-15

### Changed
- **Single-package layout**: the repository root is now one installable
  `glaze` package (`info.rkt` with `collection 'multi`); the former
  `glaze` metapackage, `glaze-lib`, `glaze-cli`, `glaze-doc`, and
  `glaze-test` packages are now collections inside it. One install, one
  version, one catalog entry:
  - `raco pkg install glaze` (catalog) or `raco pkg install --link .`
    (checkout) installs everything — library, `raco glaze` CLI, docs,
    tests.
  - All public module paths are unchanged (`glaze`, `glaze/server`,
    `glaze/webview/main`, ...); nothing to migrate for app code.
  - `glaze-lib/` was renamed to `glaze/` and the test suite flattened
    from `glaze-test/glaze/test/` to `glaze-test/`.
  - `examples/` and `scripts/` carry collection-level `info.rkt` files
    so `raco setup` never compiles them.

## [0.4.0] - 2026-08-30

### Added
- **Windows desktop notifications**: `notify!` now works on all three
  platforms — Windows drives a WinRT toast through Windows PowerShell 5.1
  (present on every Windows 10/11 install), attributing to PowerShell's
  registered AppUserModelID; same blessed-subprocess pattern as macOS
  (osascript) and Linux (notify-send). XML-escaped titles/bodies; the
  script file sidesteps command-line quoting.
- **Token bootstrap hardening**: `run-app` opens the window at a one-time
  capability URL (`/?glaze-token=...`); the server exchanges the token for
  an `HttpOnly` cookie (was: `SameSite=Strict` only) and redirects to the
  clean path. **Breaking-ish:** `GET /glaze/api.js` no longer sets the
  cookie — it previously handed the token to any local caller able to read
  an openly-served endpoint, which defeated the API token entirely.
  Pages are unaffected (the redirect happens before app code runs);
  programmatic clients keep using `X-Glaze-Token`.

### Changed
- **Single shared pump thread** for all macOS webview windows (previously
  one pump thread per window, all contending for the same main run loop).
  The pump starts with the first window, exits with the last; the
  0 -> 1 open-count transition makes restart race-free.
- Windows opened with `orderFrontRegardless`, a no-op normally — a
  mitigation for the background-session white screen (see below).

### Fixed
- Multi-window macOS apps no longer spawn one OS-thread per window; the
  new multi-window e2e loads two distinct pages, closes one, verifies the
  survivor still services fresh navigations, and asserts the shared pump
  exits.

### Known issues (updated)
- Background-session white screen: windows are now also ordered front
  unconditionally; a `nohup`-detached probe on macOS 26 composites and
  captures correctly. If a white window is ever seen again, compare
  `webview-title`/`webview-url` (they work) against `webview-capture!`
  (`#f` = not composited) and prefer relaunching from a foreground
  terminal over debugging glaze.

## [0.3.0] - 2026-08-16

### Added (packaging & distribution)
- **`glaze` meta package**: `raco pkg install --auto glaze` now installs the
  library, CLI, and documentation in one command from the Racket package
  catalog. The repo follows the standard multi-package layout (meta package
  in `glaze/`, no root package), mirroring `typed-racket` / `srfi`.
- Version metadata (`0.3.0`) on the packages; CI badge and release badge in
  the READMEs; Scribble documentation extended to cover `glaze/sys`, the SSE
  event bus, `define-api-routes` + the generated JS client, update checks,
  and the security model; README platform table updated (Linux `#:devtools?`
  and Windows resize-follow are done).

### Added (system integrations)
- **`glaze/sys`**: clipboard (get/set, NSPasteboard / Win32 / GTK FFI),
  desktop notifications (osascript / notify-send; Windows pending tray or
  WinRT wiring), open/reveal paths with OS handlers, and a portable
  single-instance lock (derived-port bind, no lockfiles).
- **Window controls**: `webview-set-title!` / `webview-set-size!` /
  `webview-set-fullscreen!` across all backends.
- **macOS AppKit now loads explicitly** in the tray and sys backends:
  previously NSStatusBar & friends resolved to NULL in processes that
  hadn't loaded WebKit (which incidentally pulls AppKit in), so a
  tray-only app silently no-opped.

### Added (hardening)
- **API token** (opt-in): `start-server`/`run-app` accept `#:api-token`
  (string, or `#t` in run-app to auto-generate via make-api-token). Guards
  capabilities (API routes + the SSE stream) — not resources: static files
  and the api.js bootstrap stay open, and api.js sets the `glaze_token`
  cookie that carries the token into the page (EventSource cannot set
  headers, but same-origin requests carry cookies). Programmatic clients
  pass `X-Glaze-Token`. Missing/invalid -> 401. Honest scope: raises the
  bar against casual local callers; a determined local process can still
  fetch the token — full local isolation is not achievable over plain HTTP.
- **Error reporting**: `current-glaze-error-reporter` parameter feeds API
  handler failures (the 500 path) to `run-app`'s `#:on-error`.
- **Update checking** (`glaze/update`): `check-update` fetches a JSON
  manifest ({"version","url","notes"}), semver-aware numeric comparison
  ("1.10" > "1.9"); `run-app`'s `#:check-update` + `#:current-version`
  print and broadcast `update-available` on the event bus. Deliberately
  stops at notification — replacing a running app is a per-distribution
  decision.
- `run-app` now forwards `#:events` (routes + push in one call) and
  exposes `current-api-token` / `make-api-token`.
- Linux `#:devtools?` (WebKitGTK inspector, retry-until-realized); Windows
  webview follows window resizes (WM_SIZE -> put_Bounds).

### Added (commercial polish)
- **Event push** (`glaze/events` + SSE): make-event-bus / bus-broadcast! feed a
  built-in `GET /glaze/events` Server-Sent-Events endpoint (keepalive every
  15s, per-subscriber bounded backlog with drop-on-overflow, disconnect
  cleanup). The browser fallback gets push for free — same origin.
- **define-api-routes** (`glaze/api-macros`): one declaration yields a
  callable Racket procedure, a route with typed/optional/:path parameters
  (bad input -> 400 naming the parameter; handler errors stay 500), and a
  generated JS client entry.
- **Generated JS client**: `GET /glaze/api.js` derives `glaze.api.*`
  functions (path params become arguments), `glaze.call`, and `glaze.on`
  (EventSource wrapper) from the registered routes. Disable with
  `#:serve-api-client? #f`.
- **DNS-rebinding guard**: Host-header validation on every request
  (127.0.0.1/localhost/[::1]); hostile origins get 403.
- **macOS standard menus**: Edit (Cmd+Z/X/C/V/A) and Window (Cmd+W/M) —
  without an Edit menu, keyboard shortcuts silently do nothing in webview
  text fields.
- `start-server` rejects non-event-bus `#:events` arguments;
  `request-json-body` returns the empty hash for absent/empty bodies.

### Fixed (Phase 3)
- **Windows WebView2 root cause found and fixed**: the long-standing
  "COM apartment" diagnosis was wrong — `get_CoreWebView2` was being called
  at vtable slot 3 (actually `get_IsVisible`, which writes a BOOL into the
  out-pointer), yielding a garbage pointer that crashed on any vtable
  access. All vtable indices are now verified against the official
  Microsoft.Web.WebView2 SDK header. The backend additionally: AddRefs and
  retains the controller/CoreWebView2 for post-open navigate, implements
  title/url (get_DocumentTitle / get_Source; UTF-16 walked directly —
  bytes-open-converter is one-directional) and capture! (PrintWindow ->
  DIB -> BMP (little-endian headers) -> PowerShell PNG), sizes the WebView
  to the client area, and wires WM_CLOSE to on-close.
- Linux backend: capture! via gdk_pixbuf (get_from_window lives in
  libgtk-3, needs real window dimensions); ffi-lib gains multiarch
  absolute-path fallbacks (Racket's dlopen misses /lib/x86_64-linux-gnu
  for some libraries).
- **All three webview backends pass the real-window CI e2e** (macOS,
  Windows, Linux/Xvfb): open, load, capture, navigate, close, on-close.
- CI: pre-existing failures fixed (root meta-package install path,
  tray-stub naming, raco-exe --gui on macOS, .app Resources creation).
- `open-window`/`open-webview` accept `#:devtools?` (macOS:
  setInspectable:; Windows: OpenDevToolsWindow; Linux: not yet).

### Added (Phase 3)
- **JavaScript bridge** (`glaze/api`): real JSON routing over the frontend
  server — `GET`/`POST`/`PUT`/`DELETE` route values with `:param` capture,
  `request-json-body` (jsexpr, symbol keys), jsexpr auto-wrapping, 500-JSON
  on handler errors; unmatched paths fall through to static SPA serving.
  Replaces the old no-op `define-api` macro. One code path works in the
  webview, the browser fallback, and curl.
- **`run-app`** (`glaze/app`): one-call composition — free-port picking,
  server + API + webview window lifecycle, `#:on-ready` hook (agent
  verification point), graceful system-browser fallback with explicit
  shutdown semantics.
- **`start-server` now verifies the listener is accepting** before
  returning; bind/listen failures surface as a clear error instead of a
  later "connection refused" (fixes a long-standing flaky e2e symptom).
- **Linux webview backend structurally fixed**: the blocking `gtk_main` call
  (which would freeze the whole Racket scheduler) is replaced by a
  g_main_context_iteration pump with scheduler yields, mirroring the
  verified macOS design; `destroy`-signal on-close registry; `title`/`url`
  wired to WebKitGTK getters. Runtime-verification on a Linux host pending.
- **Examples**: hello (minimal run-app), counter (JS↔Racket bridge),
  agent-verify (no-human UI verification), tray-demo, webview-demo.
- Support matrix + framework comparison in README (en/zh).
- **Native WebView embedding** (`glaze/webview`): public `open-window` /
  `open-webview` API with platform backend dispatch (windows/macos/linux/stub),
  mirroring the tray design and falling back to the stub when native deps are
  missing. `#:fallback-browser?` opens the system browser when the native
  backend is unavailable.
- **Verification APIs** (agent-friendly): `webview-title`, `webview-url`, and
  `webview-capture!` (window screenshot to PNG) let automated callers assert
  on UI state without a human at the screen. Fully implemented on macOS;
  other backends degrade to `#f`.
- **Windows backend** (pure Racket FFI): the WebView2 async init chain through
  controller delivery is verified working via hand-built COM CompletedHandler
  vtables; ships `WebView2Loader.dll`. Completing `Navigate` is pending a COM
  apartment/lifetime fix.
- **macOS backend** (`ffi/unsafe/objc`, verified end-to-end): NSWindow + WKWebView
  with a manual run-loop pump (`runMode:beforeDate:`) that services AppKit events
  and WebKit's IPC sources without blocking Racket's scheduler; window delegate
  delivers `#:on-close`; autoresizing WKWebView; programmatic close and
  `webview-navigate` both supported.
- **Linux backend** (`ffi/unsafe`): GtkWindow + WebKitGTK 4.1 skeleton.

## [0.2.0] - 2026-08-14

### Added
- **Frontend asset bundling**: `start-server` (canonical entry, `start-dev-server`
  kept as alias); expanded MIME table (webp, avif, wasm, mp4, mjs, …);
  `define-runtime-path`-based embedded public dir so packaged apps resolve
  assets without depending on the working directory.
- **System tray** (`glaze/tray`): cross-platform API
  (`make-tray`, `tray-set-tooltip!`, `tray-set-icon!`, `tray-set-menu!`,
  `tray-close`) with pure-Racket-FFI backends — Windows
  (`Shell_NotifyIconW`), macOS (`NSStatusItem` via `ffi/unsafe/objc`), Linux
  (`libayatana-appindicator` + `libgtk-3`). Gracefully degrades to a no-op stub
  when native libraries are missing.
- **App packaging** (`raco glaze build`): wraps `raco exe` + `raco distribute`,
  bundles `public/` next to the executable, post-processes the macOS `.app`
  `Info.plist`. `--installer` flag produces platform installers
  (msi / dmg / AppImage) and falls back to zip / tar.gz when the toolchain is
  absent.
- CI `package` job builds a sample app on all three OSes and uploads the
  distribution + installer as artifacts.

## [0.1.0] - 2026-05-08

### Added
- Local HTTP server for serving web frontend
- Static file serving from `public/` directory
- `raco glaze init <name>` to scaffold new projects
- `raco glaze dev` to start dev server with auto-open browser
- Cross-platform browser opener (Windows/macOS/Linux)
- MIT License
