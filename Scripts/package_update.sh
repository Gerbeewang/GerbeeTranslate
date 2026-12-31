#!/bin/bash
# Run on the release machine after building the public Universal DMG.
set -euo pipefail
cd "$(dirname "$0")/.."
version="$(plutil -extract CFBundleShortVersionString raw GerbeeTranslate/Resources/Info.plist)"
output=".build/release-v$version"
mkdir -p "$output"

build_and_sign() {
  local suffix="$1"
  local name="GerbeeTranslate-$version-$suffix.dmg"
  cp "build/GerbeeTranslate-$version.dmg" "$output/$name"
  hdiutil verify "$output/$name" >/dev/null
  swift Scripts/sign_update.swift "$output/$name" >&2
  echo "$name"
}

name="$(build_and_sign universal)"
# Also publish a -arm64.dmg alias of the same Universal image so older clients
# (<= 1.3.x) that hard-code "...-arm64.dmg" can still update to a Universal build.
legacy_name="$(build_and_sign arm64)"

swiftc -swift-version 6 -target arm64-apple-macosx15.0 \
    GerbeeTranslate/Core/FileTransfer.swift GerbeeTranslate/Core/UpdateInstaller.swift \
    Tests/UpdateTests.swift -o .build/check-update
.build/check-update "$output/$name"
.build/check-update "$output/$legacy_name"

(cd "$output" && shasum -a 256 \
  "$name" "$name.sig" \
  "$legacy_name" "$legacy_name.sig" > SHA256SUMS.txt)
echo "Release v$version: $output/$name (+ $legacy_name alias), .sig files, SHA256SUMS.txt"
