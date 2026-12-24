#lang racket/base

;; Release kit ownership for `raco glaze init`. A fresh Glaze project must
;; ship everything a commercial release needs as real files: version
;; carriers, CI, a release workflow, signing scripts, an updater test and
;; the fail-closed update client. Only the secrets stay with the operator.

(require racket/file
         racket/format
         racket/path
         racket/string
         (only-in glaze/private/ed25519-public read-public-key-components))

(provide release-kit-files
         write-release-kit!
         agents-release-section
         release-gate-report)

;; `raco glaze doctor --release`: the in-repository half of the release
;; contract. Each finding is (id status message) with status pass | skip |
;; fail. The trust root is "skip" while nothing is pinned (a fresh scaffold
;; before scripts/update-keys.sh) and "fail" as soon as it is partial, so a
;; half-configured client can never ship.
(define (release-gate-report root)
  (define (at . parts)
    (apply build-path root parts))
  (define (text path)
    (and (file-exists? (apply at path)) (file->string (apply at path))))
  (define updates? (file-exists? (at "shared" "update.rktd")))
  (define missing
    (for/list ([file (in-list (release-kit-files #:updates? updates?))]
               #:unless (file-exists? (at file)))
      file))
  (define release-yml (text '(".github" "workflows" "release.yml")))
  (define ci-yml (text '(".github" "workflows" "ci.yml")))
  (define readme (text '("README.md")))
  (define agents (text '("AGENTS.md")))
  (define kit
    (cond
      [(pair? missing)
       (list "release kit is complete"
             "fail"
             (format "missing ~a; regenerate them from a fresh `raco glaze init`" missing))]
      [(or (not (regexp-match? #rx"UPDATE_ED25519_PRIVATE_KEY" release-yml))
           (not (regexp-match? #rx"make-update-manifest\\.sh" release-yml)))
       (list
        "release workflow signs the feed"
        "fail"
        ".github/workflows/release.yml must consume UPDATE_ED25519_PRIVATE_KEY through scripts/make-update-manifest.sh")]
      [(or (not (regexp-match? #rx"check-release-version" ci-yml))
           (not (regexp-match? #rx"tests/update-test\\.rkt" ci-yml)))
       (list
        "release workflow signs the feed"
        "fail"
        ".github/workflows/ci.yml must run `raco glaze check-release-version` and `raco test tests/update-test.rkt`")]
      [(not (and readme (regexp-match? #px"(?m:^## Install)" readme)))
       (list "release kit is complete" "fail" "README.md has no `## Install` section")]
      [(and agents (regexp-match? #px"待建|\\bTBD\\b|to be built|lands with|implement later" agents))
       (list
        "release kit is complete"
        "fail"
        "AGENTS.md still defers release infrastructure; the kit is generated, remove the deferral")]
      [else (list "release kit is complete" "pass" "every kit file is present and wired")]))
  (define trust
    (cond
      [(not updates?)
       (list "update trust root is configured"
             "skip"
             "no shared/update.rktd (project created with --without-updates)")]
      [else
       (define cfg
         (with-handlers ([exn:fail? (lambda (_) #f)])
           (call-with-input-file (at "shared" "update.rktd") read)))
       (define key-id (and cfg (hash-ref cfg 'key-id #f)))
       (define key-file (and cfg (hash-ref cfg 'public-key #f)))
       (define feed (and cfg (hash-ref cfg 'feed-url #f)))
       (cond
         [(not cfg)
          (list "update trust root is configured" "fail" "shared/update.rktd is not readable")]
         [(and (not key-id) (not key-file) (or (not feed) (string=? feed "")))
          (list "update trust root is configured"
                "skip"
                "not pinned yet: run scripts/update-keys.sh and fill feed-url")]
         [(not (and (string? key-id) (string? key-file)))
          (list "update trust root is configured"
                "fail"
                "key-id and public-key must both be set (scripts/update-keys.sh pins them)")]
         [(not (and (string? feed) (regexp-match? #px"^https://" feed)))
          (list "update trust root is configured" "fail" "feed-url must be an https:// URL")]
         [(not (and (file-exists? (at "shared" key-file))
                    (with-handlers ([exn:fail? (lambda (_) #f)])
                      (call-with-values
                       (lambda () (read-public-key-components (at "shared" key-file)))
                       (lambda (public der)
                         (and (= (bytes-length public) 32) (= (bytes-length der) 44)))))))
          (list "update trust root is configured"
                "fail"
                (format "shared/~a is not an Ed25519 SubjectPublicKeyInfo" key-file))]
         [else
          (list "update trust root is configured"
                "pass"
                (format "feed ~a, key id ~a" feed key-id))])]))
  (list kit trust))

;; Every file the kit writes relative to the project root. `doctor --release`
;; uses the same list so a missing file is a named finding, not a surprise.
(define (release-kit-files #:updates? [updates? #t])
  (append '("VERSION" "info.rkt"
                      "CHANGELOG.md"
                      "README.md"
                      ".gitignore"
                      "scripts/update-keys.sh"
                      "scripts/make-update-manifest.sh"
                      "tests/update-test.rkt"
                      ".github/workflows/ci.yml"
                      ".github/workflows/release.yml")
          (if updates?
              '("app/update.rkt" "shared/update.rktd")
              '())))

(define (write-file path content [mode #o644])
  (make-directory* (path-only path))
  (call-with-output-file path (lambda (out) (display content out)) #:exists 'replace)
  ;; Windows rejects POSIX permission values; the executable bit only
  ;; matters where the scripts are run directly (POSIX shells).
  (unless (eq? (system-path-convention-type) 'windows)
    (file-or-directory-permissions path mode)))

;; Rackunit reads the generated suite through dynamic-require; the cases live
;; in a `test` submodule so the file is also a plain module.
(define (update-test name)
  (format
   #<<TEST
#lang racket/base

;; Trust-root contract for ~a. Every case fails closed: a manifest that is
;; not signed by the pinned key, with the pinned key id, over the exact
;; payload bytes, must never be accepted.
(module+ test
  (require rackunit
           racket/file
           json
           net/base64
           racket/port
           glaze/update
           glaze/signing)

  (define scratch (make-temporary-file "~~a-update-test" 'directory))
  (dynamic-wind
   void
   (lambda ()
     (unless (openssl-available?)
       (printf "openssl 3 not available; skipping signature cases\n"))
     (define-values (private public)
       (if (openssl-available?)
           (signing-keygen #:private-key (build-path scratch "private.pem")
                           #:public-key (build-path scratch "public.pem"))
           (values #f #f)))
     (define foreign
       (and private
            (call-with-values (lambda () (signing-keygen #:private-key (build-path scratch "foreign.pem")
                            #:public-key (build-path scratch "foreign-public.pem"))) (lambda (private-public _public) private-public))))
     (define manifest
       (update-manifest "~a" "9.9.9" 1 'stable "2026-01-01T00:00:00Z" "0.0.0" #f #t 100 '()))
     (define (signed key)
       (define payload (update-manifest->payload-bytes manifest))
       (define signature (sign-bytes payload #:private-key key))
       (string->bytes/utf-8
        (jsexpr->string
         (hasheq 'schema 1
                 'payload (bytes->string/utf-8 (base64-encode payload #""))
                 'signature (hasheq 'algorithm "ed25519" 'key_id "~a" 'value signature)))))
     (define (verify bytes public-key #:key-id [key-id "~a"])
       (call-with-input-bytes bytes
         (lambda (in) (verify-signed-update-manifest in public-key #:key-id key-id))))
     (when private
       (define good (signed private))
       (check-equal? (update-manifest-version (verify good public)) "9.9.9")
       ;; Another key id is rejected even though the signature is valid.
       (check-exn #rx"unexpected key" (lambda () (verify good public #:key-id "other")))
       ;; A foreign key is rejected.
       (check-exn #rx"verification failed" (lambda () (verify (signed foreign) public)))
       ;; One altered payload byte breaks the signature.
       (define wrapper (call-with-input-bytes good read-json))
       (define payload (hash-ref wrapper 'payload))
       (define tampered-payload
         (string-append (if (string=? (substring payload 0 1) "A") "B" "A")
                        (substring payload 1)))
       (define tampered
         (string->bytes/utf-8
          (jsexpr->string (hash-set wrapper 'payload tampered-payload))))
       (check-exn #rx"verification failed" (lambda () (verify tampered public)))))
   (lambda () (delete-directory/files scratch))))
TEST
   name
   name
   name
   name))

(define (app-update name)
  (format
   #<<UPDATE
#lang racket/base

;; Fail-closed update client for ~a. The trust root lives in
;; shared/update.rktd (feed URL, key id, public key) so rotating the key is
;; a data change, not a code change. Until scripts/update-keys.sh pins a key
;; every entry point raises: an unpinned client must not fetch anything.

(require racket/file
         racket/runtime-path
         glaze/update
         glaze/managed-update)

(define-runtime-path config-path "../shared/update.rktd")
(define-runtime-path shared-dir "../shared")

;; Keep equal to VERSION and info.rkt; `raco glaze check-release-version
;; --carrier VERSION` does not read this file, so bump it with the rest.
(define current-version "0.1.0")

(define (read-config)
  (call-with-input-file config-path read))

;; The public key file the config names, resolved relative to shared/.
;; #f until scripts/update-keys.sh pins one.
(define (public-key-path)
  (and (hash-ref (read-config) 'public-key #f)
       (build-path shared-dir (hash-ref (read-config) 'public-key))))

(define (trust-root-configured?)
  (define cfg (read-config))
  (and (hash-ref cfg 'feed-url #f)
       (hash-ref cfg 'key-id #f)
       (let ([key (public-key-path)])
         (and key (file-exists? key)))))

(define (platform)
  (case (system-type 'os)
    [(macosx) 'macos]
    [(windows) 'windows]
    [else 'linux]))

(define (architecture)
  (if (equal? (system-type 'arch) 'aarch64) 'arm64 'x64))

(define (update-config #:rollout-bucket [bucket 0])
  (unless (trust-root-configured?)
    (error 'update
           "the update trust root is not configured; run scripts/update-keys.sh and fill feed-url in shared/update.rktd"))
  (define cfg (read-config))
  (updater-config (hash-ref cfg 'application-id)
                  current-version
                  (string->symbol (hash-ref cfg 'channel "stable"))
                  (platform)
                  (architecture)
                  (public-key-path)
                  (hash-ref cfg 'key-id)
                  bucket
                  (* 512 1024 1024)))

;; Returns a controller in its initial state; the caller starts the check
;; and polls `managed-updater-state` on its own schedule.
(define (make-updater download-dir #:rollout-bucket [bucket 0])
  (make-managed-updater (update-config #:rollout-bucket bucket)
                        (hash-ref (read-config) 'feed-url)
                        download-dir))

(provide trust-root-configured?
         update-config
         make-updater)
UPDATE
   name))

(define (update-config-rktd name)
  (format #<<RKTD
;; Update trust root for ~a. Read by app/update.rkt and
;; scripts/make-update-manifest.sh.
;;   feed-url        HTTPS location of update-manifest.json (a release asset):
;;                   https://github.com/<org>/<repo>/releases/latest/download/update-manifest.json
;;   application-id  must equal `application_id` in every signed manifest.
;;   key-id          the key id the client accepts; scripts/update-keys.sh pins it.
;;   public-key      public key file relative to shared/; #f until pinned.
;;   channel         stable or beta.
#hasheq((application-id . "io.glaze.~a")
         (feed-url . "")
         (key-id . #f)
         (public-key . #f)
         (channel . "stable"))
RKTD
          name
          name))

(define (update-keys-script name)
  (format
   #<<KEYS
#!/usr/bin/env bash
# Generate the Ed25519 keypair that signs ~a update manifests and pin the
# public half into the project. The private key is a one-shot artifact
# OUTSIDE the repository: vault it, store it as the repository secret, then
# delete it.
#
#   scripts/update-keys.sh [key-id]
#
# Rotating means: run with a new key id, ship a release that trusts the new
# key, then sign with it. Never remove the old key before that release.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAME="$(basename "$ROOT")"
KEY_ID="${1:-${GLAZE_UPDATE_KEY_ID:-$NAME-$(date +%Y-%m)}}"
OUT="${TMPDIR:-/tmp}/$NAME-update-keys"

if [[ -f "$OUT/private.pem" ]]; then
  echo "error: $OUT/private.pem already exists; vault and delete it first (rotation: pass a new key id after removing it)" >&2
  exit 1
fi

raco glaze updater-keygen --out "$OUT" --pin-config "$ROOT/shared/update.rktd" --key-id "$KEY_ID"

echo
echo "Private key (one-shot, vault and delete): $OUT/private.pem"
echo "Store its PEM text as the repository secret UPDATE_ED25519_PRIVATE_KEY:"
echo "  gh secret set UPDATE_ED25519_PRIVATE_KEY --repo <org>/<repo> < $OUT/private.pem"
echo "Pinned: shared/update.rktd (key-id, public-key) and shared/update-public.pem."
echo "Now fill feed-url in shared/update.rktd."
KEYS
   name))

(define (make-update-manifest-script name)
  (format
   #<<MANIFEST
#!/usr/bin/env bash
# Build and sign update-manifest.json for a ~a release: one self-contained
# signed wrapper whose Ed25519 signature covers the exact payload bytes.
#
#   scripts/make-update-manifest.sh <tag> <dist-dir> <key.pem> [key-id]
#
#   <tag>      release tag, e.g. v0.1.0 (must match VERSION)
#   <dist>     directory holding the release artifacts:
#                ~a-<ver>-macos-arm64.zip   ~a-<ver>-macos-x64.zip
#                ~a-<ver>-windows-x64.zip   ~a-<ver>-windows-x64.msi
#                ~a-<ver>-linux-x64.tar.gz
#   <key.pem>  Ed25519 private key PEM (CI: the UPDATE_ED25519_PRIVATE_KEY
#              secret written to RUNNER_TEMP). Never lives in the repository.
#   <key-id>   optional; defaults to the id pinned in shared/update.rktd
#
# Release guard: the signing key must be the one pinned in
# shared/update-public.pem and the key id must match the pin, or every
# client would reject the feed.
set -euo pipefail

TAG="${1:?usage: make-update-manifest.sh <tag> <dist-dir> <key.pem> [key-id]}"
DIST="${2:?usage: make-update-manifest.sh <tag> <dist-dir> <key.pem> [key-id]}"
KEY="${3:?usage: make-update-manifest.sh <tag> <dist-dir> <key.pem> [key-id]}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="${TAG#v}"
FILE_VERSION="$(cat "$ROOT/VERSION")"
[[ "$VERSION" == "$FILE_VERSION" ]] || {
  echo "error: tag $TAG does not match VERSION '$FILE_VERSION'" >&2; exit 1; }
[[ -f "$KEY" ]] || { echo "error: missing signing key $KEY" >&2; exit 1; }
LOWER="$(printf '%s' "~a" | tr '[:upper:]' '[:lower:]')"
[[ -f "$ROOT/shared/update-public.pem" ]] || {
  echo "error: shared/update-public.pem is missing; run scripts/update-keys.sh" >&2; exit 1; }

BASE_URL="${RELEASE_ASSET_BASE_URL:-https://github.com/${GITHUB_REPOSITORY:?set GITHUB_REPOSITORY or RELEASE_ASSET_BASE_URL}/releases/download/$TAG}"

for artifact in "$DIST/$LOWER-$VERSION-macos-arm64.zip" \
                "$DIST/$LOWER-$VERSION-macos-x64.zip" \
                "$DIST/$LOWER-$VERSION-windows-x64.zip" \
                "$DIST/$LOWER-$VERSION-windows-x64.msi" \
                "$DIST/$LOWER-$VERSION-linux-x64.tar.gz"; do
  [[ -f "$artifact" ]] || { echo "error: missing $artifact" >&2; exit 1; }
done

SCRIPT="$(mktemp "${TMPDIR:-/tmp}/glaze-manifest-XXXXXX.rkt")"
trap 'rm -f "$SCRIPT"' EXIT

cat > "$SCRIPT" <<'RKT'
#lang racket/base
;; args: <app-name> <version> <base-url> <dist-dir> <root> <key-path> [key-id]
(require glaze/update
         glaze/signing
         (only-in glaze/private/ed25519-public read-public-key-components)
         racket/file
         racket/format
         racket/list
         racket/string
         racket/system)

(define (arg n) (vector-ref (current-command-line-arguments) n))
(define app-name (arg 0))
(define version (arg 1))
(define base-url (arg 2))
(define dist (path->complete-path (arg 3)))
(define root (path->complete-path (arg 4)))
(define key-path (path->complete-path (arg 5)))
(define config (call-with-input-file (build-path root "shared" "update.rktd") read))
(define app-id (hash-ref config 'application-id))
(define pinned-id (hash-ref config 'key-id))
(define key-id (if (and (= 7 (vector-length (current-command-line-arguments)))
                        (not (string=? (arg 6) "")))
                   (arg 6)
                   pinned-id))
(unless (and (string? key-id) (string? pinned-id) (string=? key-id pinned-id))
  (raise-arguments-error 'make-update-manifest
         "the key id must be a string equal to the key id pinned in shared/update.rktd"
         "given" key-id "pinned" pinned-id))

;; Release guard: the private key signing the feed must pair with the
;; public key the application pins. The public half is derived with the
;; OpenSSL 3 CLI (the same binary that signs).
(define-values (pinned-public _)
  (read-public-key-components (build-path root "shared" "update-public.pem")))
(define openssl (or (openssl-path)
                    (error 'make-update-manifest
                           "OpenSSL 3 is required to derive the signing key's public half")))
(define signing-public
  (let ([der (make-temporary-file "glaze-signing-pub-~~a")]
        [err-file (make-temporary-file "glaze-signing-err-~~a")])
    (dynamic-wind
     void
     (lambda ()
       (define out (open-output-file der #:exists 'replace))
       (define err (open-output-file err-file #:exists 'replace))
       (define-values (proc _in _out _err)
         (subprocess out #f err openssl
                     "pkey" "-in" (path->string key-path) "-pubout" "-outform" "DER"))
       (close-output-port out)
       (close-output-port err)
       (subprocess-wait proc)
       (unless (zero? (subprocess-status proc))
         (error 'make-update-manifest
                "openssl pkey -pubout failed: ~~a" (file->string err-file)))
       (define-values (public _der) (read-public-key-components der))
       public)
     (lambda ()
       (delete-file der)
       (delete-file err-file)))))
(unless (equal? pinned-public signing-public)
  (error 'make-update-manifest "signing key does not match shared/update-public.pem"))

(define (artifact platform architecture file installer)
  (define path (build-path dist file))
  (unless (file-exists? path)
    (error 'make-update-manifest "missing installer: ~~a" path))
  (update-artifact platform architecture
                   (string-append base-url "/" file)
                   (string-downcase (sha256-file path))
                   (file-size path)
                   installer
                   '()
                   #f
                   'app))

(define (asset platform arch ext)
  (string-append (string-downcase app-name) "-" version "-" platform "-" arch "." ext))

(define (published-at)
  (define d (seconds->date (current-seconds) #f))
  (define (p2 n) (~~r n #:min-width 2 #:pad-string "0"))
  (format "~~a-~~a-~~aT~~a:~~a:~~aZ"
          (date-year d) (p2 (date-month d)) (p2 (date-day d))
          (p2 (date-hour d)) (p2 (date-minute d)) (p2 (date-second d))))

(define manifest
  (update-manifest app-id version 1 'stable (published-at) "0.0.0" #f #t 100
                   (list (artifact 'macos 'arm64 (asset "macos" "arm64" "zip") 'zip)
                         (artifact 'macos 'x64 (asset "macos" "x64" "zip") 'zip)
                         (artifact 'windows 'x64 (asset "windows" "x64" "zip") 'zip)
                         (artifact 'windows 'x64 (asset "windows" "x64" "msi") 'msi)
                         (artifact 'linux 'x64 (asset "linux" "x64" "tar.gz") 'tar.gz))))

(define out-path (build-path dist "update-manifest.json"))
(call-with-output-file out-path
  #:exists 'truncate/replace
  (lambda (out)
    (write-signed-update-manifest manifest key-path key-id out)))
(printf "manifest: ~~a (~~a artifacts, key-id ~~a)\n"
        out-path (length (update-manifest-artifacts manifest)) key-id)
RKT

racket "$SCRIPT" "~a" "$VERSION" "$BASE_URL" "$DIST" "$ROOT" "$KEY" "${4:-}"
MANIFEST
   name
   name
   name
   name
   name
   name
   name
   name))

(define (ci-workflow)
  #<<CI
# Generated by Glaze. Keep the glaze install identical to .github/workflows/release.yml.
name: CI

on:
  push:
    branches: [main]
  pull_request:

permissions:
  contents: read

jobs:
  test:
    name: Release preflight
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: Bogdanp/setup-racket@v1.15
        with:
          version: stable
          distribution: full
      - name: Install glaze
        run: raco pkg install --auto --no-docs --skip-installed glaze
      - name: Updater trust-root test
        run: raco test tests/update-test.rkt
      - name: Release version alignment
        run: raco glaze check-release-version --carrier VERSION
      - name: Release gate
        run: raco glaze doctor --release
CI
  )

(define (release-workflow name)
  (format
   #<<RELEASE
# Generated by Glaze. Keep the glaze install identical to .github/workflows/ci.yml.
#
# Builds every declared platform on a `v*` tag, signs update-manifest.json
# with the repository secret UPDATE_ED25519_PRIVATE_KEY (PEM text) and
# publishes a draft GitHub release. Promote the draft to Latest only after
# clean-install, upgrade and recovery checks on each platform.
#
# Repository secrets this workflow consumes:
#   UPDATE_ED25519_PRIVATE_KEY      update-feed signing key (PEM text;
#                                   scripts/update-keys.sh shows how to store it)
#   DEVELOPER_ID_P12_B64, DEVELOPER_ID_P12_PASSWORD,
#   ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_P8_B64
#                                   macOS Developer ID signing and notarization.
#                                   A tag release without them fails instead of
#                                   shipping an ad-hoc signed build.
name: Release

on:
  push:
    tags: ['v*']
  workflow_dispatch:

permissions:
  contents: write

concurrency:
  group: release-${{ github.ref }}
  cancel-in-progress: false

env:
  APP_NAME: "~a"

jobs:
  preflight:
    name: Release preflight
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: Bogdanp/setup-racket@v1.15
        with:
          version: stable
          distribution: full
      - name: Install glaze
        run: raco pkg install --auto --no-docs --skip-installed glaze
      - name: Version alignment (tag, info.rkt, CHANGELOG, VERSION)
        if: github.event_name == 'push'
        run: raco glaze check-release-version "$GITHUB_REF_NAME" --carrier VERSION
      - name: Release gate
        run: raco glaze doctor --release
      - name: Updater trust-root test
        run: raco test tests/update-test.rkt
      - name: Require the update signing secret before the builds
        if: github.event_name == 'push'
        env:
          UPDATE_ED25519_PRIVATE_KEY: ${{ secrets.UPDATE_ED25519_PRIVATE_KEY }}
        run: |
          if [[ -z "${UPDATE_ED25519_PRIVATE_KEY:-}" ]]; then
            echo "::error::UPDATE_ED25519_PRIVATE_KEY missing; refusing unsigned release"
            exit 1
          fi

  build:
    name: Build ${{ matrix.label }}
    needs: preflight
    runs-on: ${{ matrix.runner }}
    strategy:
      fail-fast: false
      matrix:
        include:
          - { label: "macOS arm64", runner: macos-latest,   arch: arm64, racket-arch: arm64 }
          - { label: "macOS x64",   runner: macos-15-intel, arch: x64,   racket-arch: x64 }
          - { label: "Linux x64",   runner: ubuntu-latest,  arch: x64,   racket-arch: x64 }
          - { label: "Windows x64", runner: windows-latest, arch: x64,   racket-arch: x64 }
    env:
      MACOS_SIGNING_CONFIGURED: ${{ secrets.DEVELOPER_ID_P12_B64 != '' && secrets.ASC_KEY_P8_B64 != '' }}
      IS_TAG_RELEASE: ${{ startsWith(github.ref, 'refs/tags/v') }}
    steps:
      - uses: actions/checkout@v4
      - name: Resolve version
        shell: bash
        run: |
          if [ "$GITHUB_EVENT_NAME" = "workflow_dispatch" ]; then
            echo "VERSION=$(cat VERSION)" >> "$GITHUB_ENV"
          else
            echo "VERSION=${GITHUB_REF_NAME#v}" >> "$GITHUB_ENV"
          fi
      - uses: Bogdanp/setup-racket@v1.15
        with:
          architecture: ${{ matrix.racket-arch }}
          version: stable
          distribution: full
      - name: Install glaze
        run: raco pkg install --auto --no-docs --skip-installed glaze
      - name: Install Linux packaging toolchains
        if: runner.os == 'Linux'
        run: |
          sudo apt-get update
          sudo apt-get install -y rpm
          curl -sL -o /usr/local/bin/appimagetool \
            "https://github.com/AppImage/appimagetool/releases/download/continuous/appimagetool-x86_64.AppImage"
          chmod +x /usr/local/bin/appimagetool
      - name: Install WiX 5
        if: runner.os == 'Windows'
        shell: bash
        run: dotnet tool install --global wix --version 5.0.2

      - name: Provision Developer ID certificate
        if: runner.os == 'macOS' && env.MACOS_SIGNING_CONFIGURED == 'true'
        env:
          DEVELOPER_ID_P12_B64: ${{ secrets.DEVELOPER_ID_P12_B64 }}
          DEVELOPER_ID_P12_PASSWORD: ${{ secrets.DEVELOPER_ID_P12_PASSWORD }}
        run: |
          set -euo pipefail
          P12="$RUNNER_TEMP/developer-id.p12"
          KEYCHAIN="$RUNNER_TEMP/build.keychain-db"
          KEYCHAIN_PASSWORD="$(openssl rand -hex 24)"
          printf '%s' "$DEVELOPER_ID_P12_B64" | base64 --decode > "$P12"
          security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
          security set-keychain-settings -lut 21600 "$KEYCHAIN"
          security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
          security import "$P12" -k "$KEYCHAIN" -P "$DEVELOPER_ID_P12_PASSWORD" -T /usr/bin/codesign
          security set-key-partition-list -S apple-tool:,apple: -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN" > /dev/null
          security list-keychains -s "$KEYCHAIN" $(security list-keychains | tr -d '"')
          rm -f "$P12"
          IDENTITY_NAME="$(security find-identity -v -p codesigning "$KEYCHAIN" | grep 'Developer ID Application' | head -1 | sed -E 's/^[^"]*"(.*)"$/\1/')"
          test -n "$IDENTITY_NAME"
          echo "MACOS_SIGN_IDENTITY=$IDENTITY_NAME" >> "$GITHUB_ENV"
      - name: Store notarytool credentials
        if: runner.os == 'macOS' && env.MACOS_SIGNING_CONFIGURED == 'true'
        env:
          ASC_KEY_ID: ${{ secrets.ASC_KEY_ID }}
          ASC_ISSUER_ID: ${{ secrets.ASC_ISSUER_ID }}
          ASC_KEY_P8_B64: ${{ secrets.ASC_KEY_P8_B64 }}
        run: |
          set -euo pipefail
          P8="$RUNNER_TEMP/asc-api-key.p8"
          printf '%s' "$ASC_KEY_P8_B64" | base64 --decode > "$P8"
          xcrun notarytool store-credentials ASC_NOTARY \
            --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID" --key "$P8"
          rm -f "$P8"
      - name: Tag releases require macOS signing credentials
        if: runner.os == 'macOS' && env.MACOS_SIGNING_CONFIGURED != 'true' && env.IS_TAG_RELEASE == 'true'
        run: |
          echo "::error::Tag releases must be production-signed: set DEVELOPER_ID_P12_B64, DEVELOPER_ID_P12_PASSWORD, ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_P8_B64 before tagging."
          exit 1

      - name: Build
        shell: bash
        run: |
          set -euo pipefail
          ARGS=(--entry main.rkt --name "$APP_NAME" --version "$VERSION" --installer --out dist)
          if [[ "$RUNNER_OS" == "macOS" && "$MACOS_SIGNING_CONFIGURED" == "true" ]]; then
            ARGS+=(--sign "$MACOS_SIGN_IDENTITY" --notarize ASC_NOTARY)
          elif [[ "$RUNNER_OS" == "macOS" ]]; then
            ARGS+=(--sign -)
          fi
          raco glaze build "${ARGS[@]}"
          ls -la dist

      - name: Collect artifacts (macOS, Linux)
        if: runner.os != 'Windows'
        shell: bash
        run: |
          set -euo pipefail
          LOWER="$(printf '%s' "$APP_NAME" | tr '[:upper:]' '[:lower:]')"
          ARCH="${{ matrix.arch }}"
          mkdir -p out
          if [[ "$RUNNER_OS" == "macOS" ]]; then
            (cd dist && zip -qry "../out/$LOWER-$VERSION-macos-$ARCH.zip" "$APP_NAME.app")
          else
            test -f "dist/$APP_NAME.deb"
            (cd dist && tar czf "../out/$LOWER-$VERSION-linux-$ARCH.tar.gz" \
              $(ls | grep -v -E '\.(sha256|deb|rpm|AppImage)$' | grep -v '^AppDir$'))
          fi
          ls -la out
      - name: Collect artifacts (Windows)
        if: runner.os == 'Windows'
        shell: pwsh
        run: |
          $lower = $env:APP_NAME.ToLower()
          $arch = "${{ matrix.arch }}"
          if (-not (Test-Path "dist/$($env:APP_NAME).msi")) { throw "missing dist/$($env:APP_NAME).msi" }
          New-Item -ItemType Directory -Force out | Out-Null
          Move-Item "dist/$($env:APP_NAME).msi" "out/$lower-$($env:VERSION)-windows-$arch.msi"
          Compress-Archive -Path dist/* -DestinationPath "out/$lower-$($env:VERSION)-windows-$arch.zip"
          Get-ChildItem out
      - uses: actions/upload-artifact@v4
        with:
          name: build-${{ matrix.arch }}-${{ runner.os }}
          path: out/*
          if-no-files-found: error

  publish:
    name: Publish draft release
    needs: build
    if: github.event_name == 'push'
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: Bogdanp/setup-racket@v1.15
        with:
          version: stable
          distribution: full
      - name: Install glaze
        run: raco pkg install --auto --no-docs --skip-installed glaze
      - uses: actions/download-artifact@v4
        with:
          path: dist
          merge-multiple: true
      - name: Verify payload set and build SHA256SUMS
        shell: bash
        run: |
          set -euo pipefail
          LOWER="$(printf '%s' "$APP_NAME" | tr '[:upper:]' '[:lower:]')"
          VERSION="${GITHUB_REF_NAME#v}"
          for suffix in macos-arm64.zip macos-x64.zip windows-x64.zip windows-x64.msi linux-x64.tar.gz; do
            test -s "dist/$LOWER-$VERSION-$suffix" || { echo "::error::Missing dist/$LOWER-$VERSION-$suffix"; exit 1; }
          done
          (cd dist && sha256sum "$LOWER-$VERSION"-* | LC_ALL=C sort -k2 > SHA256SUMS && sha256sum --check SHA256SUMS)
      - name: Sign the update feed
        shell: bash
        env:
          UPDATE_ED25519_PRIVATE_KEY: ${{ secrets.UPDATE_ED25519_PRIVATE_KEY }}
        run: |
          set -euo pipefail
          KEY_PEM="$RUNNER_TEMP/update-signing-key.pem"
          trap 'rm -f "$KEY_PEM"' EXIT
          printf '%s\n' "$UPDATE_ED25519_PRIVATE_KEY" > "$KEY_PEM"
          scripts/make-update-manifest.sh "$GITHUB_REF_NAME" dist "$KEY_PEM"
          test -s dist/update-manifest.json
          BASE_URL="https://github.com/$GITHUB_REPOSITORY/releases/download/$GITHUB_REF_NAME"
          # Offline gate: the signed feed, the real files and the required
          # targets must agree before anything is uploaded.
          raco glaze verify-release-assets dist/update-manifest.json dist \
            shared/update-public.pem --base-url "$BASE_URL" \
            --require macos:arm64:zip:app --require macos:x64:zip:app \
            --require windows:x64:msi:app --require linux:x64:tar.gz:app
      - name: Extract changelog section
        shell: bash
        run: |
          VERSION="${GITHUB_REF_NAME#v}"
          awk -v ver="## [$VERSION]" '
            index($0, ver) { seen=1; next }
            seen && /^## \[/ { exit }
            seen { print }' CHANGELOG.md > RELEASE-NOTES.md
          test -s RELEASE-NOTES.md || { echo "::error::empty release notes; add a ## [$VERSION] section to CHANGELOG.md"; exit 1; }
      - name: Create draft release
        env:
          GH_TOKEN: ${{ github.token }}
        shell: bash
        run: |
          VERSION="${GITHUB_REF_NAME#v}"
          gh release create "$GITHUB_REF_NAME" dist/* \
            --draft \
            --title "$APP_NAME v$VERSION" --notes-file RELEASE-NOTES.md
RELEASE
   name))

(define (write-release-kit! root name #:updates? [updates? #t])
  (define lower (string-downcase name))
  (define (at . parts)
    (apply build-path root parts))
  (write-file (at "VERSION") "0.1.0\n")
  (write-file (at "info.rkt")
              #<<INFO
#lang info

;; Version carriers read by `raco glaze check-release-version`. Keep
;; `version`, `release-version`, VERSION and the CHANGELOG heading in sync;
;; the release preflight refuses to tag otherwise.
(define version "0.1")
(define release-version "0.1.0")
INFO
              )
  (write-file (at "CHANGELOG.md")
              (format #<<CHANGELOG
# Changelog

All notable changes to ~a are documented in this file.
The format follows [Keep a Changelog](https://keepachangelog.com/) and
[Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.1.0] - 2026-01-01

- Initial release.
CHANGELOG
                      name))
  (write-file (at ".gitignore") (string-append "dist/\n" "compiled/\n" "update-keys/\n"))
  (write-file (at "README.md")
              (format #<<README
# ~a

A native desktop application built with [Glaze](https://github.com/turlamai-labs/glaze).

## Develop

```
raco glaze dev
racket verify.rkt
raco test tests/update-test.rkt
```

## Install

Download the installer for your platform from the
[releases](https://github.com/OWNER/REPO/releases) page:

| Platform | Artifact |
| --- | --- |
| macOS (Apple Silicon) | `~a-<version>-macos-arm64.zip` |
| macOS (Intel) | `~a-<version>-macos-x64.zip` |
| Windows | `~a-<version>-windows-x64.msi` (or the portable `.zip`) |
| Linux | `~a-<version>-linux-x64.tar.gz` |

`SHA256SUMS` lists every published file; `update-manifest.json` is the
signed update feed the application verifies against the key pinned in
`shared/update-public.pem`.

## Release

1. Update `info.rkt`, `VERSION` and `CHANGELOG.md` together.
2. `raco glaze check-release-version --carrier VERSION` must pass.
3. Push `v<version>`; `.github/workflows/release.yml` builds, signs and
   publishes a draft release. Verify clean install, upgrade and recovery
   on each platform, then promote the draft.
README
                      (string-downcase name)
                      lower
                      lower
                      lower
                      lower))
  (write-file (at "scripts" "update-keys.sh") (update-keys-script name) #o755)
  (write-file (at "scripts" "make-update-manifest.sh") (make-update-manifest-script name) #o755)
  (write-file (at "tests" "update-test.rkt") (update-test name))
  (write-file (at ".github" "workflows" "ci.yml") (ci-workflow))
  (write-file (at ".github" "workflows" "release.yml") (release-workflow name))
  (when updates?
    (write-file (at "app" "update.rkt") (app-update name))
    (write-file (at "shared" "update.rktd") (update-config-rktd name)))
  (void))

(define agents-release-section
  #<<AGENTS
## Release and updates

- The release kit (`VERSION`, `info.rkt`, `CHANGELOG.md`, `scripts/`,
  `tests/update-test.rkt`, `.github/workflows/`) is generated by
  `raco glaze init`; `raco glaze doctor --release` refuses an incomplete kit
  or an unpinned update trust root.
- Bump `info.rkt`, `VERSION` and `CHANGELOG.md` in the same commit; CI runs
  `raco glaze check-release-version --carrier VERSION`.
- `scripts/update-keys.sh` pins the update key into `shared/update.rktd` and
  `shared/update-public.pem`; the private key only ever lives in the
  repository secret `UPDATE_ED25519_PRIVATE_KEY`.
- A `v*` tag publishes a draft release; promote it only after per-platform
  install, upgrade and recovery checks.
AGENTS
  )
