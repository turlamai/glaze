# Windows page appearance: implementation and acceptance contract

Tracking: #176. The isolated-profile runtime implementation passed live page media-query acceptance on Windows x64 and ARM64; the integrated candidate still needs final release qualification. Shared profiles and unsupported runtimes retain titlebar-only behavior.

## API and ownership

Use WebView2's documented profile appearance API, not an injected CSS
override. Query the retained CoreWebView2 for ICoreWebView2_13, get the
associated ICoreWebView2Profile, and read/set PreferredColorScheme.
Release both owned interface references even if a later call fails.
Check HRESULT and the out pointer at each boundary. Do not call a
vtable slot until the SDK layout has been checked.

Reference:
- https://learn.microsoft.com/en-us/microsoft-edge/webview2/reference/win32/icorewebview2_13
- https://learn.microsoft.com/en-us/microsoft-edge/webview2/reference/win32/icorewebview2profile
- https://learn.microsoft.com/en-us/dotnet/api/microsoft.web.webview2.core.corewebview2profile.preferredcolorscheme

Build and run scripts/webview2-theme-abi.cpp against the official SDK
headers on x64 and ARM64 to verify slot indices and enum values before
adding Racket FFI bindings. Also verify the ICoreWebView2_13 IID against
that same SDK. The probe is not part of the release build. Both x64 and ARM64 passed in run 47593938424: get_Profile=105, get_PreferredColorScheme=8, put_PreferredColorScheme=9, AUTO/LIGHT/DARK=0/1/2, IID f75f09a8-667e-4983-88d6-c8773f315e84. Do not add an SDK dependency to end-user packages.

## Scope and compatibility

- Default data folders are unique per Glaze window. Profile appearance
  can be set independently for these windows.
- GLAZE_WEBVIEW2_DATA_DIR can explicitly select a shared data folder.
  Multiple windows can share the default profile, so a per-window
  request must not silently change every other window's page theme.
  Preserve existing titlebar-only behavior for shared data folders
  until an explicit profile-wide policy or independent profile identity
  is supported; document this limitation.
- Apply AUTO for system-following mode, including on reopen where an
  earlier preferred scheme might have been persisted. Do not override
  high contrast/unknown accessibility state.
- Apply explicit light/dark before first navigation where supported.
  Runtime changes must preserve the last accepted request on failure;
  distinguish native titlebar success from page scheme success rather
  than claiming both succeeded when only one changed.
- Older runtimes without ICoreWebView2_13 must not crash or lose existing
  titlebar appearance behavior. Report limited page support.

## Native acceptance

Use a page which reports matchMedia('(prefers-color-scheme: dark)')
through a title or bridge message and updates it on the change event.

1. Verify explicit light and dark at first navigation.
2. Switch light -> dark -> system without reload and observe the page.
3. Open two default-profile-isolated windows with opposite themes.
   Change and close one; the other must remain unchanged.
4. Verify shared-data-folder behavior without mutating another window's
   preferred scheme.
5. Reopen and test system-following, high contrast, older runtime
   fallback, and packaged Windows x64/ARM64 builds.
6. Check the existing lifecycle gates and temporary COM interface
   release paths. Keep the prior Windows E2E candidate as a fallback.

## Recorded evidence and remaining gates

- Windows x64: CI run [47662718641, job 146123675570](https://github.com/turlamai-labs/glaze/actions/runs/47662718641/job/146123675570).
- Windows ARM64: Desktop Architectures run [47662718639, job 146123675365](https://github.com/turlamai-labs/glaze/actions/runs/47662718639/job/146123675365).
- Both ran with explicit light and dark requests accepted. Both observed
  opposite page schemes in independent windows, live media-query change,
  and restoration of the original system scheme.
- The format-only follow-up has x64 E2E success in [47727011721, job 146327509985](https://github.com/turlamai-labs/glaze/actions/runs/47727011721/job/146327509985).
- Hosted Windows CI now treats rejection of explicit schemes as a
  failure, rather than silently skipping their assertions. Local runs
  log unavailable capability and skip dependent cases.
- First-document startup appearance, surviving window after close,
  and configured-data-directory non-mutation tests are added but not
  yet validated. The shared-profile test uses a fresh temporary profile
  and one live window; it does not claim concurrent shared-profile
  multi-window acceptance.
- High-contrast changes, old runtime fallback, packaged visual caption
  acceptance and startup flash still require separate evidence.

A native caption and page theme are separate surfaces. Keep #176 open
until its remaining acceptance gates are met.
