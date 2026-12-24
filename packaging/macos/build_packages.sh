#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BASE_VERSION="${VERSION:-$(awk '/^version:/ {gsub(/\r/,"",$2); split($2,a,"+"); print a[1]; exit}' "$ROOT/pubspec.yaml")}"
BASE_VERSION="${BASE_VERSION:-0.1.0}"
PACKAGE_VERSION="${DISPLAY_VERSION:-$BASE_VERSION}"
PACKAGE_VERSION="${PACKAGE_VERSION#v}"
APP="$ROOT/build/macos/Build/Products/Release/hyperconnect_flutter.app"
DIST="$ROOT/dist/macos"

if [ ! -d "$APP" ]; then
  echo "macOS app bundle not found: $APP" >&2
  exit 1
fi

rm -rf "$DIST"
mkdir -p "$DIST/portable" "$DIST/installer"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Best-effort ad-hoc signature so the bundle is internally consistent.
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true

# ---------- Portable zip ----------
ZIP="$DIST/portable/hyperconnect_flutter-${PACKAGE_VERSION}-macos-portable.zip"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
echo "Built portable: $ZIP"

# ---------- DMG installer (drag to Applications) ----------
DMG_ROOT="$TMP/dmgroot"
mkdir -p "$DMG_ROOT"
cp -R "$APP" "$DMG_ROOT/HyperConnect.app"
ln -s /Applications "$DMG_ROOT/Applications"
DMG="$DIST/installer/hyperconnect_flutter-${PACKAGE_VERSION}-macos-installer.dmg"
hdiutil create -volname "HyperConnect" -srcfolder "$DMG_ROOT" -ov -format UDZO "$DMG" >/dev/null
echo "Built dmg: $DMG"

# ---------- PKG installer (installs to /Applications) ----------
PKG="$DIST/installer/hyperconnect_flutter-${PACKAGE_VERSION}-macos-installer.pkg"
pkgbuild --component "$APP" --install-location /Applications \
  --identifier com.hyperconnect.flutter --version "${PACKAGE_VERSION}" "$PKG" >/dev/null
echo "Built pkg: $PKG"

ls -lh "$DIST/portable" "$DIST/installer"
