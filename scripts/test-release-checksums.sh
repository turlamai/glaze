#!/usr/bin/env bash
set -euo pipefail
verify="$(cd "$(dirname "$0")" && pwd)/verify-release-checksums.sh"
root="$(mktemp -d)"
trap 'rm -rf -- "$root"' EXIT
version=0.20.0
make_fixture() {
  rm -rf -- "$root/assets"
  mkdir -p "$root/assets"
  (
    cd "$root/assets"
    for suffix in zip windows-x64.msi macos-arm64.dmg linux-amd64.deb linux-x86_64.rpm linux-x86_64.AppImage; do
      if [[ "$suffix" == zip ]]; then asset="glaze-$version.zip"; else asset="glaze-$version-$suffix"; fi
      printf 'fixture %s\n' "$asset" > "$asset"
      sha256sum "$asset" > "$asset.sha256"
    done
    # Match Windows producer's line endings.
    sed -i 's/$/\r/' "glaze-$version-windows-x64.msi.sha256"
  )
}
expect_failure() {
  local label="$1"
  if bash "$verify" "$root/assets" "$version"; then
    echo "Unexpected success: $label" >&2
    exit 1
  fi
  test ! -e "$root/assets/SHA256SUMS"
  echo "PASS: $label rejected"
}
make_fixture
bash "$verify" "$root/assets" "$version"
(cd "$root/assets" && sha256sum -c SHA256SUMS)
test "$(wc -l < "$root/assets/SHA256SUMS")" -eq 6
echo "PASS: six producer checksums including CRLF"
make_fixture
printf 'tampered\n' >> "$root/assets/glaze-$version.zip"
expect_failure "modified asset"
make_fixture
sed -i 's/\.zip$/-wrong.zip/' "$root/assets/glaze-$version.zip.sha256"
expect_failure "wrong sidecar filename"
make_fixture
rm "$root/assets/glaze-$version-linux-amd64.deb.sha256"
expect_failure "missing checksum"
make_fixture
rm "$root/assets/glaze-$version-macos-arm64.dmg"
expect_failure "missing asset"
make_fixture
printf '\nextra\n' >> "$root/assets/glaze-$version.zip.sha256"
expect_failure "extra checksum content"
