#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BASE_VERSION="${VERSION:-$(awk '/^version:/ {gsub(/\r/,"",$2); split($2,a,"+"); print a[1]; exit}' "$ROOT/pubspec.yaml")}"
BASE_VERSION="${BASE_VERSION:-0.1.0}"
PACKAGE_VERSION="${DISPLAY_VERSION:-$BASE_VERSION}"
PACKAGE_VERSION="${PACKAGE_VERSION#v}"
BUNDLE="$ROOT/build/linux/x64/release/bundle"
DIST="$ROOT/dist/linux"
ICON="$ROOT/packaging/common/app_icon.png"
DESKTOP="$ROOT/packaging/linux/hyperconnect-flutter.desktop"

if [ ! -x "$BUNDLE/hyperconnect_flutter" ]; then
  echo "Linux release bundle not found: $BUNDLE" >&2
  exit 1
fi

rm -rf "$DIST"
mkdir -p "$DIST/portable" "$DIST/installer"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PORTABLE_NAME="hyperconnect_flutter-${PACKAGE_VERSION}-linux-x64"

# ---------- Portable tar.gz ----------
mkdir -p "$TMP/portable/$PORTABLE_NAME"
cp -a "$BUNDLE/." "$TMP/portable/$PORTABLE_NAME/"
cp "$ICON" "$TMP/portable/$PORTABLE_NAME/hyperconnect-flutter.png"
tar -C "$TMP/portable" -czf "$DIST/portable/${PORTABLE_NAME}-portable.tar.gz" "$PORTABLE_NAME"
echo "Built portable: $DIST/portable/${PORTABLE_NAME}-portable.tar.gz"

# ---------- .deb installer ----------
if command -v dpkg-deb >/dev/null 2>&1; then
  DEB_ROOT="$TMP/debroot"
  APP_DIR="$DEB_ROOT/opt/hyperconnect-flutter"
  mkdir -p "$APP_DIR" "$DEB_ROOT/DEBIAN" "$DEB_ROOT/usr/bin" \
    "$DEB_ROOT/usr/share/applications" \
    "$DEB_ROOT/usr/share/icons/hicolor/256x256/apps"
  cp -a "$BUNDLE/." "$APP_DIR/"
  ln -s /opt/hyperconnect-flutter/hyperconnect_flutter "$DEB_ROOT/usr/bin/hyperconnect-flutter"
  cp "$DESKTOP" "$DEB_ROOT/usr/share/applications/hyperconnect-flutter.desktop"
  cp "$ICON" "$DEB_ROOT/usr/share/icons/hicolor/256x256/apps/hyperconnect-flutter.png"
  SIZE_KB="$(du -sk "$APP_DIR" | awk '{print $1}')"
  cat > "$DEB_ROOT/DEBIAN/control" <<CONTROL
Package: hyperconnect-flutter
Version: ${PACKAGE_VERSION}
Section: utils
Priority: optional
Architecture: amd64
Installed-Size: ${SIZE_KB}
Depends: libgtk-3-0t64 | libgtk-3-0, libx11-6, libxi6, libegl1, libgl1, liblzma5, libstdc++6
Maintainer: WWNNL <WWNNL_@outlook.com>
Description: Xiaomi HyperConnect desktop client (Flutter implementation)
 File transfer, cross-device clipboard, device discovery and LAN PC-to-PC
 clipboard sync for Xiaomi HyperConnect devices.
CONTROL
  chmod 0644 "$DEB_ROOT/DEBIAN/control"
  DEB_NAME="hyperconnect_flutter-${PACKAGE_VERSION}-linux-amd64.deb"
  dpkg-deb --build --root-owner-group "$DEB_ROOT" "$DIST/installer/$DEB_NAME" >/dev/null
  echo "Built deb: $DIST/installer/$DEB_NAME"
else
  echo "dpkg-deb not found; skipping .deb" >&2
fi

# ---------- .rpm installer ----------
DISPLAY_VERSION="$PACKAGE_VERSION" bash "$ROOT/packaging/linux/build_rpm.sh"

ls -lh "$DIST/portable" "$DIST/installer"
