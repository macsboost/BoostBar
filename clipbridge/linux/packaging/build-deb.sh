#!/bin/sh
# Builds clipbridge_<version>_all.deb into build/clipbridge/. Run from the repository root.
set -eu
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
VER="$(cat "$ROOT/clipbridge/VERSION")"
OUT="$ROOT/build/clipbridge"
PKG="$OUT/pkg"
rm -rf "$PKG"; mkdir -p "$PKG/DEBIAN" "$PKG/usr/lib/clipbridge/clipbridge" "$PKG/usr/bin" "$PKG/usr/share/applications"
cp "$ROOT"/clipbridge/linux/clipbridge/*.py "$PKG/usr/lib/clipbridge/clipbridge/"
cp "$ROOT/clipbridge/vectors/v1.json" "$PKG/usr/lib/clipbridge/clipbridge/v1.json"
cp "$ROOT/clipbridge/VERSION" "$PKG/usr/lib/clipbridge/clipbridge/VERSION"
cat > "$PKG/usr/bin/clipbridge" <<'SH'
#!/bin/sh
exec env PYTHONPATH=/usr/lib/clipbridge python3 -m clipbridge "$@"
SH
chmod 755 "$PKG/usr/bin/clipbridge"
cat > "$PKG/usr/share/applications/clipbridge.desktop" <<'D'
[Desktop Entry]
Type=Application
Name=ClipBridge
Comment=Copy on one machine, paste on another
Exec=clipbridge --show
Icon=edit-paste
Categories=Utility;
D
cat > "$PKG/DEBIAN/control" <<C
Package: clipbridge
Version: $VER
Section: utils
Priority: optional
Architecture: all
Depends: python3 (>= 3.10), python3-gi, python3-gi-cairo, python3-cairo, gir1.2-gtk-3.0, gir1.2-gdkpixbuf-2.0, python3-cryptography
Recommends: gir1.2-ayatanaappindicator3-0.1, bluez, fuse3
Replaces: clipbridge-beta
Conflicts: clipbridge-beta
Maintainer: MacsBoost <sales@macsboost.com>
Description: ClipBridge, one clipboard across your computers
 Copies and pastes between Macs, Windows PCs, Linux machines and Android phones
 on the same network or over Bluetooth, with no account and no server.
C
dpkg-deb --build --root-owner-group "$PKG" "$OUT/clipbridge_${VER}_all.deb"
echo "built $OUT/clipbridge_${VER}_all.deb"
