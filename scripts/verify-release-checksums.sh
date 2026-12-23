#!/usr/bin/env bash
# Verify the original producer checksums before creating the public digest list.
set -euo pipefail
if [[ $# -ne 2 || ! "$2" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "usage: $0 <release-dir> <version>" >&2
  exit 2
fi
cd "$1"
version="$2"
tmp="$(mktemp .SHA256SUMS.XXXXXX)"
trap 'rm -f -- "$tmp"' EXIT
for asset in \
  "glaze-$version.zip" \
  "glaze-$version-windows-x64.msi" \
  "glaze-$version-macos-arm64.dmg" \
  "glaze-$version-linux-amd64.deb" \
  "glaze-$version-linux-x86_64.rpm" \
  "glaze-$version-linux-x86_64.AppImage"; do
  if [[ ! -f "$asset" || ! -s "$asset" || ! -f "$asset.sha256" || ! -s "$asset.sha256" ]]; then
    echo "Missing or empty release asset/checksum: $asset" >&2
    exit 1
  fi
  expected="$(cat -- "$asset.sha256")"
  # PowerShell writes a trailing CRLF; command substitution strips LF.
  expected="${expected%$'\r'}"
  actual="$(sha256sum -- "$asset")"
  if [[ "$expected" != "$actual" ]]; then
    echo "Producer checksum mismatch: $asset" >&2
    exit 1
  fi
  printf '%s\n' "$actual" >> "$tmp"
done
LC_ALL=C sort -k2 -o "$tmp" "$tmp"
sha256sum -c "$tmp"
test "$(grep -c '^' "$tmp")" -eq 6
mv -- "$tmp" SHA256SUMS
