#!/usr/bin/env bash
# Builds dist/BoostBar.app.
#
#   ./scripts/build-app.sh [version]
#
# Environment:
#   UNIVERSAL=1          arm64 + x86_64 (needs full Xcode)
#   EDITION=direct       (default) Developer ID build with every feature → dist/BoostBar.zip
#   EDITION=appstore     sandboxed Mac App Store build → dist/BoostBar.pkg
#   EDITION=appstore-test  the App Store edition's code and sandbox, signed with the Developer ID so it runs from a
#                        download (to try the sandbox on a real Mac) → dist/BoostBar-AppStore-Test.zip. No tip jar.
#   NOTICE=full          (default) App Store editions: the "what's different" notice has a button and the web address
#   NOTICE=no-button     … the address as plain text, no button
#   NOTICE=no-address    … the list only (fallbacks in case App Review objects to pointing at the full version)
#   SIGN_IDENTITY        codesign identity ("-" = ad-hoc). App Store: "Apple Distribution: …"
#   INSTALLER_IDENTITY   App Store only: "3rd Party Mac Developer Installer: …" / "Mac Installer Distribution"
#   PROVISION_PROFILE    App Store only: path to the Mac App Store .provisionprofile
#   TEAM_ID              App Store only: e.g. S6K8YB57AB
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:-$(tr -d '[:space:]' < VERSION)}"
BUILD="${BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
EDITION="${EDITION:-direct}"

ARGS=(-c release)
if [[ "${UNIVERSAL:-0}" == "1" ]]; then ARGS+=(--arch arm64 --arch x86_64); fi
STORE=0
if [[ "$EDITION" == "appstore" || "$EDITION" == "appstore-test" ]]; then STORE=1; fi
if [[ "$STORE" == "1" ]]; then
  ARGS+=(-Xswiftc -DAPPSTORE)
  case "${NOTICE:-full}" in
    full) ;;
    no-button) ARGS+=(-Xswiftc -DAPPSTORE_NOTICE_NO_BUTTON) ;;
    no-address) ARGS+=(-Xswiftc -DAPPSTORE_NOTICE_NO_ADDRESS) ;;
    *) echo "NOTICE must be full, no-button or no-address" >&2; exit 1 ;;
  esac
fi

swift build "${ARGS[@]}"
BIN_DIR="$(swift build "${ARGS[@]}" --show-bin-path)"

APP="dist/BoostBar.app"
rm -rf dist
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/BoostBar" "$APP/Contents/MacOS/BoostBar"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD/" Resources/Info.plist > "$APP/Contents/Info.plist"
cp Resources/SupportBanner.jpg "$APP/Contents/Resources/"
cp Resources/RadarWindow.html "$APP/Contents/Resources/"     # the radar window (Weather piece ▸ click)
if [[ "$STORE" != "1" ]]; then
  cp clipbridge/vectors/v1.json "$APP/Contents/Resources/ClipBridgeVectors.json"   # BoostBar --clipbridge-selftest
else
  # App Store editions: no usage text for features they don't have (lid-closed sleep's admin prompt, ClipBridge)
  PL="$APP/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Delete :NSAppleEventsUsageDescription" "$PL"
  /usr/libexec/PlistBuddy -c "Delete :NSBluetoothAlwaysUsageDescription" "$PL"
  /usr/libexec/PlistBuddy -c "Delete :NSBonjourServices" "$PL"
  /usr/libexec/PlistBuddy -c "Set :NSLocalNetworkUsageDescription Reads a weather station you pick in Settings (Tempest, Ecowitt or Davis). Lets holiday lights receive a light stream or DMX (Art-Net, sACN) from your network when you turn that on." "$PL"
  plutil -lint "$PL"
  # docs/appstore/differences.md must say what the app's notice says
  if ! "$APP/Contents/MacOS/BoostBar" --edition-differences | diff -u docs/appstore/differences.md -; then
    echo "docs/appstore/differences.md is out of date: run BoostBar --edition-differences > docs/appstore/differences.md" >&2
    exit 1
  fi
fi
cp LICENSE THIRD-PARTY-NOTICES.txt "$APP/Contents/Resources/"   # About ▸ Licenses opens these

# App icon (.icns) from the 1024 px master
if [[ -f Resources/AppIcon-1024.png ]] && command -v iconutil >/dev/null; then
  ICONSET="$(mktemp -d)/AppIcon.iconset"; mkdir -p "$ICONSET"
  for s in 16 32 128 256 512; do
    sips -z $s $s Resources/AppIcon-1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    d=$((s*2)); sips -z $d $d Resources/AppIcon-1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  # 16 and 32 px: simplified art (just the bolt and the eyes), from scripts/icon/make_small_icons.py
  [[ -f Resources/AppIcon-16.png ]] && cp Resources/AppIcon-16.png "$ICONSET/icon_16x16.png"
  [[ -f Resources/AppIcon-32.png ]] && cp Resources/AppIcon-32.png "$ICONSET/icon_16x16@2x.png" && cp Resources/AppIcon-32.png "$ICONSET/icon_32x32.png"
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
fi

IDENTITY="${SIGN_IDENTITY:--}"

# Screen savers (direct edition): no longer inside the app. They're the "Greatest Thing Since Flying Bread Screensaver
# Pack", a separate download (dist/BoostBar-Screensavers-macOS.zip) that BoostBar offers and installs on request.
if [[ "$STORE" != "1" && "${SKIP_SAVER:-0}" != "1" ]]; then
  SAVER_ARGS=(--force --options runtime --sign "$IDENTITY")
  [[ "$IDENTITY" != "-" ]] && SAVER_ARGS+=(--timestamp)
  PACK="dist/Screensavers"
  rm -rf "$PACK" dist/BoostBar-Screensavers-macOS.zip
  mkdir -p "$PACK"
  for pair in "cars:BoostBar Flying Cars" "starships:BoostBar Starships" "starlink:BoostBar Starlink" "jetrace:BoostBar Watercraft Racing"; do
    SAVER="$PACK/${pair#*:}.saver"
    ./scripts/build-saver.sh "$SAVER" "$VERSION" "$BUILD" "${pair%%:*}"
    codesign "${SAVER_ARGS[@]}" "$SAVER"
  done
  (cd "$PACK" && ditto -c -k --sequesterRsrc . ../BoostBar-Screensavers-macOS.zip)
  echo "Built the screensaver pack dist/BoostBar-Screensavers-macOS.zip"
fi

if [[ "$EDITION" == "appstore" ]]; then
  : "${TEAM_ID:?TEAM_ID is required for the App Store edition}"
  [[ -n "${PROVISION_PROFILE:-}" ]] && cp "$PROVISION_PROFILE" "$APP/Contents/embedded.provisionprofile"
  ENT="$(mktemp -d)/BoostBar-AppStore.entitlements"
  sed "s/__TEAM_ID__/$TEAM_ID/g" Resources/BoostBar-AppStore.entitlements.in > "$ENT"
  codesign --force --options runtime --timestamp --entitlements "$ENT" --sign "$IDENTITY" "$APP"
  codesign --verify --strict --verbose=2 "$APP"
  if [[ -n "${INSTALLER_IDENTITY:-}" ]]; then
    productbuild --component "$APP" /Applications --sign "$INSTALLER_IDENTITY" dist/BoostBar.pkg
  else
    productbuild --component "$APP" /Applications dist/BoostBar.pkg
  fi
  echo "Built App Store package dist/BoostBar.pkg (version $VERSION, build $BUILD)"
elif [[ "$EDITION" == "appstore-test" ]]; then
  # The same sandbox, without the two App Store identifiers (those need the App Store provisioning profile)
  ENT="$(mktemp -d)/BoostBar-AppStore-Test.entitlements"
  cp Resources/BoostBar-AppStore.entitlements.in "$ENT"
  /usr/libexec/PlistBuddy -c "Delete :com.apple.application-identifier" "$ENT"
  /usr/libexec/PlistBuddy -c "Delete :com.apple.developer.team-identifier" "$ENT"
  SIGN_ARGS=(--force --options runtime --entitlements "$ENT" --sign "$IDENTITY")
  [[ "$IDENTITY" != "-" ]] && SIGN_ARGS+=(--timestamp)
  codesign "${SIGN_ARGS[@]}" "$APP"
  codesign --verify --strict --verbose=2 "$APP"
  TEST_APP="dist/BoostBar App Store Test.app"      # its own name, so it doesn't replace BoostBar in Applications
  mv "$APP" "$TEST_APP"
  (cd dist && ditto -c -k --keepParent "BoostBar App Store Test.app" BoostBar-AppStore-Test.zip)
  echo "Built $TEST_APP (version $VERSION, build $BUILD)"
else
  SIGN_ARGS=(--force --options runtime --entitlements Resources/BoostBar.entitlements --sign "$IDENTITY")
  [[ "$IDENTITY" != "-" ]] && SIGN_ARGS+=(--timestamp)
  codesign "${SIGN_ARGS[@]}" "$APP"
  codesign --verify --strict --verbose=2 "$APP"
  (cd dist && ditto -c -k --keepParent BoostBar.app BoostBar.zip)
  echo "Built $APP  (version $VERSION, build $BUILD)"
fi
