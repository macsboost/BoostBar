#!/usr/bin/env bash
# Builds dist/ClipBridge Beta.app and dist/ClipBridge-Beta-macOS.zip. Run from clipbridge/mac.
#   UNIVERSAL=1 for arm64 + x86_64; SIGN_IDENTITY for codesign ("-" = ad-hoc).
set -euo pipefail
cd "$(dirname "$0")"
VERSION="$(tr -d '[:space:]' < ../VERSION)"
BUILD="$(git rev-list --count HEAD 2>/dev/null || echo 1)"
ARGS=(-c release)
if [[ "${UNIVERSAL:-0}" == "1" ]]; then ARGS+=(--arch arm64 --arch x86_64); fi
swift build "${ARGS[@]}"
BIN="$(swift build "${ARGS[@]}" --show-bin-path)"
APP="dist/ClipBridge Beta.app"
rm -rf dist
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/ClipBridge" "$APP/Contents/MacOS/ClipBridge"
cp ../vectors/v1.json "$APP/Contents/Resources/v1.json"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD/" Resources/Info.plist > "$APP/Contents/Info.plist"
IDENTITY="${SIGN_IDENTITY:--}"
SIGN=(--force --options runtime --sign "$IDENTITY")
[[ "$IDENTITY" != "-" ]] && SIGN+=(--timestamp)
codesign "${SIGN[@]}" "$APP"
(cd dist && ditto -c -k --sequesterRsrc --keepParent "ClipBridge Beta.app" ClipBridge-Beta-macOS.zip)
echo "built $APP"
