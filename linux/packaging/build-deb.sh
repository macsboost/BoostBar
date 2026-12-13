#!/usr/bin/env bash
# Builds build/linux/boostbar_<VERSION>_<arch>.deb from linux/ (run from the repo root). BoostBar is all Python, so
# the amd64 and arm64 packages hold the same files; BOOSTBAR_DEB_ARCH picks which one to make (amd64 by default).
set -euo pipefail
VERSION="$(tr -d '[:space:]' < VERSION)"
# The package's own version: VERSION, unless the apt beta channel gives it one that apt can order
# (BOOSTBAR_DEB_VERSION=1.3.149~beta12 sorts before 1.3.149). The app still reports VERSION.
DEBVER="${BOOSTBAR_DEB_VERSION:-$VERSION}"
ARCH="${BOOSTBAR_DEB_ARCH:-amd64}"
OUT=build/linux
PKG="$OUT/pkg"
rm -rf "$PKG"
mkdir -p "$PKG/DEBIAN" "$PKG/usr/bin" "$PKG/usr/lib/boostbar/boostbar" "$PKG/usr/share/applications" "$PKG/usr/share/doc/boostbar"

cp linux/boostbar/*.py linux/boostbar/radar_window.html "$PKG/usr/lib/boostbar/boostbar/"
# ClipBridge's cores (clipbridge/linux/clipbridge) and the shared test messages, for Settings > ClipBridge
mkdir -p "$PKG/usr/lib/boostbar/clipbridge"
cp clipbridge/linux/clipbridge/*.py "$PKG/usr/lib/boostbar/clipbridge/"
cp clipbridge/vectors/v1.json "$PKG/usr/lib/boostbar/clipbridge/v1.json"
echo "$VERSION" > "$PKG/usr/lib/boostbar/boostbar/VERSION"
echo "$DEBVER" > "$PKG/usr/lib/boostbar/boostbar/DEBVERSION"   # what apt calls this package (the updater compares it)
cat > "$PKG/usr/bin/boostbar" <<'SH'
#!/bin/sh
PYTHONPATH=/usr/lib/boostbar${PYTHONPATH:+:$PYTHONPATH} exec python3 -m boostbar "$@"
SH
chmod 755 "$PKG/usr/bin/boostbar"
# named after the app id, so desktop notifications (alerts) are shown as BoostBar's
cp linux/packaging/boostbar.desktop "$PKG/usr/share/applications/com.macsboost.boostbar.desktop"
# the GNOME Shell top-bar extension (beta, GNOME 46): installed for everyone, off until turned on
EXT=boostbar@macsboost.com
mkdir -p "$PKG/usr/share/gnome-shell/extensions/$EXT"
cp linux/gnome-extension/$EXT/{metadata.json,extension.js,stylesheet.css} "$PKG/usr/share/gnome-shell/extensions/$EXT/"
for s in 16 24 32 48 64 128 256 512; do
  d="$PKG/usr/share/icons/hicolor/${s}x${s}/apps"
  mkdir -p "$d"
  cp "linux/packaging/icons/boostbar-$s.png" "$d/boostbar.png"
done
{ echo "Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/"
  echo "Upstream-Name: BoostBar"
  echo "Source: https://github.com/macsboost/BoostBar"
  echo
  echo "Files: *"
  echo "Copyright: 2026 MacsBoost / X1 Racing, Mac McAlpine"
  echo "License: MIT"
  sed -e 's/^$/./' -e 's/^/ /' LICENSE; } > "$PKG/usr/share/doc/boostbar/copyright"
gzip -9n -c > "$PKG/usr/share/doc/boostbar/changelog.gz" <<CH
boostbar ($DEBVER) unstable; urgency=low

  * Beta of the Linux edition. See https://github.com/macsboost/BoostBar/releases

 -- Mac McAlpine <macsboost@users.noreply.github.com>  $(date -R)
CH

find "$PKG" -type d -exec chmod 755 {} +
find "$PKG/usr" -type f ! -path "*/usr/bin/*" -exec chmod 644 {} +
SIZE="$(du -sk "$PKG/usr" | cut -f1)"
sed -e "s/@VERSION@/$DEBVER/" -e "s/@ARCH@/$ARCH/" -e "s/@SIZE@/$SIZE/" linux/packaging/control.in > "$PKG/DEBIAN/control"
DEB="$OUT/boostbar_${DEBVER}_${ARCH}.deb"
dpkg-deb --root-owner-group -Zxz --build "$PKG" "$DEB" >/dev/null
sha256sum "$DEB" | sed "s#  .*/#  #" > "$DEB.sha256"
echo "$DEB"
