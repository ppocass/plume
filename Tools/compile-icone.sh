#!/bin/bash
# Compile une icone Icon Composer (.icon) pour macOS : Assets.car (macOS 26 : clair,
# sombre, teinte, transparent) + AppIcon.icns (secours pour les macOS plus anciens).
# Usage : compile-icone.sh <Nom.icon> <dossier-sortie>   (sur un Mac avec Xcode 26 ou plus)
# L'Info.plist de l'app doit avoir CFBundleIconName = <Nom> et CFBundleIconFile = AppIcon.
set -euo pipefail
SRC="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"; OUT="$2"; NAME="$(basename "$SRC" .icon)"
TMP="$(mktemp -d)"
xcrun actool "$SRC" --compile "$TMP" --platform macosx --minimum-deployment-target 14.0 \
  --app-icon "$NAME" --output-partial-info-plist "$TMP/partial.plist" >/dev/null
mkdir -p "$OUT"
cp "$TMP/Assets.car" "$OUT/Assets.car"
cp "$TMP/$NAME.icns" "$OUT/AppIcon.icns"
rm -rf "$TMP"
echo "OK : $OUT/Assets.car + $OUT/AppIcon.icns (CFBundleIconName = $NAME)"
