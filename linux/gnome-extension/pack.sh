#!/usr/bin/env bash
# Makes build/linux/boostbar@macsboost.com.shell-extension.zip, the file extensions.gnome.org takes (not uploaded:
# that is a public post Mac makes himself). Uses `gnome-extensions pack` where GNOME Shell is installed, plain zip
# otherwise (the same three files either way). Run from the repository root.
set -euo pipefail
SRC=linux/gnome-extension/boostbar@macsboost.com
OUT=build/linux
mkdir -p "$OUT"
rm -f "$OUT/boostbar@macsboost.com.shell-extension.zip"
if command -v gnome-extensions >/dev/null; then
  gnome-extensions pack --force --out-dir="$OUT" "$SRC" >/dev/null
else
  (cd "$SRC" && zip -q -X "../../../$OUT/boostbar@macsboost.com.shell-extension.zip" metadata.json extension.js stylesheet.css)
fi
echo "$OUT/boostbar@macsboost.com.shell-extension.zip"
