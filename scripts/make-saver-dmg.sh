#!/usr/bin/env bash
# Makes the screen saver disk image people download themselves (App Store users, whose BoostBar may not install them):
# the four signed, stapled .saver bundles and a short how-to. Double-clicking a saver in it installs it.
#
#   ./scripts/make-saver-dmg.sh <folder of .saver bundles> <out.dmg> [codesign identity]
set -euo pipefail
cd "$(dirname "$0")/.."
SRC="$1"; OUT="$2"; IDENTITY="${3:-}"
VERSION="$(tr -d '[:space:]' < VERSION)"

STAGE="$(mktemp -d)/BoostBar Screen Savers"
mkdir -p "$STAGE"
for s in "$SRC"/*.saver; do ditto "$s" "$STAGE/$(basename "$s")"; done
cat > "$STAGE/How to Install.txt" <<EOF
BoostBar Screen Savers $VERSION
The Greatest Thing Since Flying Bread Screensaver Pack

1. Double-click each screen saver in this window. macOS asks whether to install it; click Install.
2. In BoostBar's Settings, open the Screen Saver tab and click "Connect to Screen Savers…" (App Store edition),
   then choose the Screen Savers folder it opens to. That lets BoostBar pass the savers your settings.
3. To use one: System Settings > Wallpaper > Screen Saver, then pick it under Other (at the end).

The full version of BoostBar, from biz-cord.com/boostbar, installs and updates these for you.

Not affiliated with SpaceX. MACSBOOST Watercraft Racing scene and models by MacsBoost (PolyForm Noncommercial 1.0.0).
EOF

rm -f "$OUT"
hdiutil create -volname "BoostBar Screen Savers" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$OUT" >/dev/null
if [[ -n "$IDENTITY" && "$IDENTITY" != "-" ]]; then
  codesign --force --timestamp --sign "$IDENTITY" "$OUT"
  codesign --verify --verbose=2 "$OUT"
fi
rm -rf "$(dirname "$STAGE")"
echo "Built $OUT"
