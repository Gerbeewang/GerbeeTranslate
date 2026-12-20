#!/bin/bash
# Run on the release machine after building the public DMG.
set -euo pipefail
cd "$(dirname "$0")/.."
version="$(plutil -extract CFBundleShortVersionString raw GerbeeTranslate/Resources/Info.plist)"
output=".build/release-v$version"
name="GerbeeTranslate-$version-arm64.dmg"
mkdir -p "$output"
cp "build/GerbeeTranslate-$version.dmg" "$output/$name"
hdiutil verify "$output/$name" >/dev/null
swift Scripts/sign_update.swift "$output/$name"
swiftc -swift-version 6 -target arm64-apple-macosx15.0 \
    GerbeeTranslate/Core/FileTransfer.swift GerbeeTranslate/Core/UpdateInstaller.swift \
    Tests/UpdateTests.swift -o .build/check-update
.build/check-update "$output/$name"
(cd "$output" && shasum -a 256 "$name" "$name.sig" > SHA256SUMS.txt)
echo "Release v$version: $output/$name, $name.sig, SHA256SUMS.txt"
