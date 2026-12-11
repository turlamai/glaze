# Releasing and updating a Glaze application

This page owns the product-side release and update policy: identity, channels,
staged rollout, rollback and the evidence an update must carry. Framework
releases are [RELEASING.md](RELEASING.md); the exact update API is in the
Scribble manual (`raco docs glaze`) and summarized in the
[README update section](../README.md#update-integrity). Code signing is
[production signing](production-signing.md).

## Release identity

- Keep `--identifier` stable for the life of the product. Glaze derives the
  MSI `UpgradeCode` and NSIS uninstall identity from it; a change makes the new
  installer a different product.
- Take over a product from another installer family explicitly. When earlier
  releases shipped under a different `UpgradeCode` (another identifier, or the
  previous packaging stack), pass it with `--replace-upgrade-code <guid>`
  (repeatable). Without it the new MSI does not see the old product: both stay
  listed in Installed apps and share one install directory with mixed files.
  The legacy product is uninstalled before the new files are written, whatever
  its version, so the takeover also works when the new stack restarted version
  numbering below the old one. MSI only; the NSIS fallback has no
  related-product table.
- Increase `--version` monotonically. The `ProductCode` rotates per version, and
  clients compare SemVer, not build numbers.
- Keep `application_id` in the update manifest equal to the installed
  application's identity; `select-update` rejects a manifest for another app.
- Publish the artifact digest with the release. The update manifest repeats
  the SHA-256 and exact byte size, and the client refuses a mismatch.

## What a release contains

| Artifact | Purpose | Notes |
| --- | --- | --- |
| `.zip` / `.tar.gz` | Portable fallback | Produced when an installer toolchain is absent; replace-atomic install plan fits this shape |
| `.msi` | Windows install/upgrade | WiX; stable `UpgradeCode`, rotating `ProductCode` |

| `.dmg` | macOS drag-install | Apple Silicon by default in Glaze's own matrix; do not claim Intel without building it |
| `.deb` / `.rpm` / `.AppImage` | Linux | One FHS payload feeds all three; the package manager owns install/upgrade for deb/rpm |
| Signed update manifest | Update discovery | Separate from OS signing; see below |

Windows installer UX policy (WiX MSI; NSIS fallback):

- **Short path by default:** the WiX minimal UI handles license acceptance,
  progress and finish, without a directory-choice or redundant confirmation
  screen. Machine-wide installation goes to Program Files and may request UAC.
- **No desktop clutter:** create one Start Menu shortcut, not a desktop icon.
  Windows Search and Settings > Installed apps remain the primary launch and
  uninstall surfaces. The NSIS fallback follows the same policy.
- **Correct ownership:** machine-wide MSI shortcut component key paths use
  HKLM, never an elevated installer's HKCU.
- **First-run control:** the WiX Finish page offers a Launch App choice,
  including after repair; full uninstall never launches the removed app.
  Silent installation remains noninteractive.
- **Identity and trust:** preserve stable identifier, publisher, UpgradeCode
  and release-signing policy. The shorter wizard does not replace Authenticode,
  timestamping or fresh-machine validation. Product-specific banner/dialog
  assets remain optional, preserving individual product identity.



Glaze's own release publishes a source ZIP plus showcase installers. An
application should publish its own artifacts and never point users at the
framework's showcase installers.

## Update channels

Glaze recognizes three channels, and the manifest is validated against its own
channel before it is signed or accepted:

| Channel | Accepts |
| --- | --- |
| `stable` | Versions without a prerelease component |
| `beta` | Stable versions and prereleases whose identifiers start with `beta` |
| `dev` | Any valid SemVer |

`select-update` requires the client channel and manifest channel to be equal;
it does not silently promote a beta client to stable. Decide the channel per
installation and keep it in the updater config.

## Staged rollout

The manifest carries `rollout` from 0 through 100 and a `minimum_version`.
`select-update` returns a candidate only when:

- the application id matches;
- the manifest version is newer than the installed version;
- the installed version is at or above `minimum_version`;
- the client's `rollout-bucket` is below `rollout`;
- an artifact matches the client platform and architecture;
- if the caller supplies `#:installer`, its authenticated installer symbol also matches.

For example, an MSI-installed application should call
`(select-update config manifest #:installer 'msi)`. A missing match returns
`#f`, never an alternative package format. Omitting the keyword retains the
historical first matching platform/architecture behavior. Persist or otherwise
determine the installed format in the application; Glaze does not infer it.

A `rollout` of 0 pauses the release; 100 offers it to everyone. Keep the
bucket stable per installation (hash the installation id) so a user does not
flap in and out of an update. If the current version is below
`minimum_version`, publish an intermediate release instead of skipping the
upgrade path.

## Signed manifests

The wrapper is schema 1: a base64 payload plus an Ed25519 `signature` with a
`key_id`. The payload binds the application id, version and build, channel,
publish time, minimum/previous version, rollback permission, rollout and the
artifact list. The field-by-field schema lives in the manual (`glaze/update`);
this page does not duplicate it.

Operational rules:

- Fetch manifests over HTTPS only; redirects must stay HTTPS and are capped.
  The default manifest read limit is 1 MiB. Waybill enforces verified TLS,
  a 10-second connection deadline, a 10-second stall deadline and a
  30-second total transfer deadline. These can be overridden per request;
  a private CA file replaces default trust roots without disabling hostname
  verification. Glaze still authenticates the signed payload independently.
- Set `expected-key-id` (the `#:key-id` argument) so a manifest signed by a
  different key is rejected even when that key is valid.
- Verify the artifact's size, SHA-256 and, when present, its Ed25519
  signature before install. `verify-file-sha256` returning `#f` covers both
  “mismatch” and “could not check”; neither is success.
- Keep update keys separate from OS signing certificates and from Permit
  issuer keys.

Key rotation: publish the new public key in the application before signing
manifests with it, keep the old key trusted for one release, and use distinct
`key_id` values so a client can tell them apart.

## Install and rollback

Use `make-replace-install-plan` for portable artifacts: it stages a file or a
whole directory (a macOS `.app` is a directory), moves the previous target to
the rollback backup, then renames the staged copy into place. A failure before
that swap leaves the installed target untouched; a restart failure restores the
backup when the manifest allows rollback. For MSI/EXE/PKG/DMG, use
`make-install-plan` with an adapter that owns elevation and process handoff;
Glaze still verifies the input and invokes the rollback procedure when
installation fails.

Rollback is invoked only when the manifest sets `rollback_allowed: true` and
the install or restart step raises. Test that path deliberately: a release
whose rollback would delete user data is worse than a failed install. The
application owns data migration, backup and restore; Glaze does not touch the
product's data.

### Experimental verified single-file update transaction

For application-owned unmanaged single-file installations only, import
`glaze/update-transaction` and call:

```racket
(apply-verified-file-update! config signed-envelope-bytes downloaded-file installed-file
                             #:installer 'appimage
                             #:stop stop-application!
                             #:health-check verify-installed-application!
                             #:restart start-application!)
```

The installer must be `'appimage` or `'portable`, and the artifact must
itself be the complete replacement file, not an archive or a native package
manager installer. The caller owns both paths, the trusted parent directory,
the pinned key and the actual installed version in the configuration.
The adapter verifies the bounded signed envelope and eligibility again,
requires the signed rollback permission, verifies the source before stopping
the application, verifies Waybill's staged copy and checks installed bytes
before and after the health probe. It never extracts archives or executes an
installer. All three callbacks accept one installed path and must approve with
exactly true. Stop must establish quiescence; health must leave no process
or open handle that could prevent rollback. The caller must also coordinate
external writers and preserve platform-required metadata (including executable
permissions); byte verification alone cannot certify those properties.

The transaction uses Waybill's shared installation lock and journal. A failed
precommit health check restores the previous file. Restart follows commit;
restart failure leaves the new file installed and must not trigger automatic
rollback. Waybill's structured exception phase is `stop`, `install` or
`restart`. An install-phase exception is not proof of successful recovery,
especially after postcommit cleanup fails. Inspect and authenticate surviving
files before restarting. Interrupted transaction recovery remains an explicit
application responsibility; this adapter does not infer which version should
survive. The existing low-level Glaze install-plan contract is unchanged.

### Ownership boundary with Waybill

Glaze owns application identity, authenticated feed selection, user-visible
update state, process handoff policy and product-specific acceptance. Waybill
owns generic HTTPS transfer, native packaging, filesystem transactions,
locking, journaling and recovery. Use released Waybill APIs through the
package catalog; qualify dependency changes with Glaze's platform matrix.
Do not copy Waybill internals or introduce a competing transaction journal.
Native package managers retain ownership of their installation lifecycle.

## Evidence for each installation shape

For every supported installation shape (portable zip, MSI, dmg, deb, rpm,
AppImage), record an N→N+1 run:

1. install version N from the published artifact;
2. start it and complete the first-run scenario;
3. check, download and install N+1 through the real manifest;
4. confirm version N+1 starts, data survived and the app reports the new
   version;
5. inject a bad signature or digest and confirm the update is rejected;
6. force an install failure and confirm rollback when allowed.

A green unit suite or a surviving process does not prove an update. Record the
artifact digests, the manifest key id, the platform and the run URL.

## What CI proves today

The package job builds the installer on each hosted platform and then exercises
the installation shape instead of only inspecting the archive:

| Shape | CI evidence |
| --- | --- |
| Windows MSI | silent install of N, payload and one uninstall entry, upgrade to N+1 with a rotated ProductCode and new DisplayVersion, uninstall by ProductCode, directory and registry entry gone |
| macOS dmg | mount, `.app` plus `/Applications` symlink, drag-style copy, bundle version and executable checked |
| Linux deb | dpkg install, launcher/library/desktop entry, upgrade to N+1 through dpkg, remove |
| Linux rpm | dnf install, version query, upgrade to N+1, erase inside a Fedora container |
| AppImage | `--appimage-extract-and-run` under Xvfb survives the launch window (early crash fails) |
| Portable update | manifest selection, artifact size/SHA-256, same-size corruption rejection, directory replacement, rollback and failed-restart restore (`update-install-flow-test.rkt`); live HTTPS manifest fetch and download against a local CA when OpenSSL 3 is available (`update-download-flow-test.rkt`) |

This is installation-shape evidence, not a claim that every release is signed:
the tag workflow can sign Apple and Windows installers when the credentials
exist, and `GLAZE_REQUIRE_SIGNED_INSTALLERS` can require either platform
independently. Apple notarization is the first target; a Windows certificate is
optional and its absence is labelled unsigned. The live HTTPS path is covered
by a local-CA test only on hosts with OpenSSL 3, not by the package job.

## Don'ts

- Do not publish a manifest before its artifacts; a client that selects a
  candidate must be able to download it.
- Do not reuse `--identifier` for a fork or a different product.
- Do not silently switch an installed product to a different update channel.
- Do not treat a missing certificate, absent installer toolchain or unsigned
  artifact as a successful release.
- Do not let a failed update delete the only backup of user data.

### Legacy signed manifest trust boundary

The schema-1 verifier checks the expected key ID and Ed25519 signature over the exact original payload bytes before parsing the manifest JSON. `read-signed-update-manifest` remains an unverified inspection API; use `verify-signed-update-manifest` before acting on any feed. This change does not migrate feeds to Keel's optional binary format or change the existing signing keys.

Schema-1 artifacts may include a signed `component` of `app`, `cli`, or
`tool`. Select it explicitly using `#:component` with `select-update`,
`make-managed-updater`, or `apply-verified-file-update!`. The default `#f`
selects only untagged artifacts (including an absent or null component).
Previously tagged metadata was ignored; callers consuming tagged feeds must
now name their component. No fallback between components is allowed. Parsed
component-tagged artifacts retain the existing eight-field artifact API;
do not rebuild them with the base constructor or base `struct-copy` and
expect the signed component to survive. Re-verify the original envelope
before installation. This supports selection and verification of legacy
feeds, not full reverse compatibility with every legacy publisher.

### Experimental managed update controller

See [managed updater](managed-updater.md) for the shared check/download lifecycle,
structured status and cancellation API. Installation and restart remain owned by
the application.
