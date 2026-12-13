#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
CHECK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/nebula-updates.XXXXXX")"
trap 'rm -rf "$CHECK_DIR"' EXIT
VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Resources/Info.plist)
ZIP="${1:-dist/Nebula-ScreenShot-${VERSION}-universal.zip}"
TARGET="$(uname -m)-apple-macos14.0"
swiftc -swift-version 5 -target "$TARGET" -emit-library -emit-module \
    -module-name NebulaCore Sources/NebulaCore/{L10n,GitHubRelease}.swift \
    -emit-module-path "$CHECK_DIR/NebulaCore.swiftmodule" -o "$CHECK_DIR/libNebulaCore.dylib"
swiftc -swift-version 5 -target "$TARGET" \
    -I "$CHECK_DIR" -L "$CHECK_DIR" -lNebulaCore -Xlinker -rpath -Xlinker "$CHECK_DIR" \
    Sources/NebulaScreenShot/{AppUpdate,PermissionResetProcess}.swift \
    Tests/UpdateChecks/main.swift -o "$CHECK_DIR/check-updates"
"$CHECK_DIR/check-updates" "$ZIP"
