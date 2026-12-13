#!/bin/sh
# Builds clipbridge-beta_<version>_all.deb into build/clipbridge/. Run from the repository root.
set -eu
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
VER="$(cat "$ROOT/clipbridge/VERSION")"
OUT="$ROOT/build/clipbridge"
PKG="$OUT/pkg"
rm -rf "$PKG"; mkdir -p "$PKG/DEBIAN" "$PKG/usr/lib/clipbridge-beta/clipbridge" "$PKG/usr/bin" "$PKG/usr/share/applications"
cp "$ROOT"/clipbridge/linux/clipbridge/*.py "$PKG/usr/lib/clipbridge-beta/clipbridge/"
cp "$ROOT/clipbridge/vectors/v1.json" "$PKG/usr/lib/clipbridge-beta/clipbridge/v1.json"
cat > "$PKG/usr/bin/clipbridge-beta" <<'SH'
#!/bin/sh
exec env PYTHONPATH=/usr/lib/clipbridge-beta python3 -m clipbridge "$@"
SH
chmod 755 "$PKG/usr/bin/clipbridge-beta"
cat > "$PKG/usr/share/applications/clipbridge-beta.desktop" <<'D'
[Desktop Entry]
Type=Application
Name=ClipBridge Beta
Comment=Copy on one machine, paste on another (BoostBar test app)
Exec=clipbridge-beta --show
Icon=edit-paste
Categories=Utility;
D
cat > "$PKG/DEBIAN/control" <<C
Package: clipbridge-beta
Version: $VER
Section: utils
Priority: optional
Architecture: all
Depends: python3 (>= 3.10), python3-gi, python3-gi-cairo, python3-cairo, gir1.2-gtk-3.0, gir1.2-gdkpixbuf-2.0, python3-cryptography
Recommends: gir1.2-ayatanaappindicator3-0.1, bluez
Maintainer: MacsBoost <sales@macsboost.com>
Description: ClipBridge Beta, the BoostBar clipboard test app
 Copies and pastes between Macs, Windows PCs and Linux machines on the same
 network, over Bluetooth, or through an optional biz-cord account.
C
dpkg-deb --build --root-owner-group "$PKG" "$OUT/clipbridge-beta_${VER}_all.deb"
echo "built $OUT/clipbridge-beta_${VER}_all.deb"
