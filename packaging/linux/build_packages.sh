#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
VERSION="${VERSION:-$(awk '/^version:/ {gsub(/\r/,"",$2); split($2,a,"+"); print a[1]; exit}' "$ROOT/pubspec.yaml")}"
VERSION="${VERSION:-0.1.0}"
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

PORTABLE_NAME="hyperconnect_flutter-${VERSION}-linux-x64"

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
Version: ${VERSION}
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
  dpkg-deb --build --root-owner-group "$DEB_ROOT" "$DIST/installer/hyperconnect_flutter_${VERSION}_amd64.deb" >/dev/null
  echo "Built deb: $DIST/installer/hyperconnect_flutter_${VERSION}_amd64.deb"
else
  echo "dpkg-deb not found; skipping .deb" >&2
fi

# ---------- .rpm installer ----------
if command -v rpmbuild >/dev/null 2>&1; then
  RPM_TOP="$TMP/rpmbuild"
  mkdir -p "$RPM_TOP"/{BUILD,RPMS,SOURCES,SPECS,SRPMS}
  mkdir -p "$RPM_TOP/SOURCES/hyperconnect-flutter"
  cp -a "$BUNDLE/." "$RPM_TOP/SOURCES/hyperconnect-flutter/"
  cp "$ICON" "$RPM_TOP/SOURCES/hyperconnect-flutter.png"
  cp "$DESKTOP" "$RPM_TOP/SOURCES/hyperconnect-flutter.desktop"
  cat > "$RPM_TOP/SPECS/hyperconnect-flutter.spec" <<SPEC
%global debug_package %{nil}
%global __strip /bin/true
%global __os_install_post %{nil}
%global _build_id_links none

Name:           hyperconnect-flutter
Version:        ${VERSION}
Release:        1
Summary:        Xiaomi HyperConnect desktop client (Flutter implementation)
License:        Proprietary
BuildArch:      x86_64
AutoReqProv:    no
Requires:       gtk3, libX11, libXi, mesa-libGL, mesa-libEGL, xz-libs

%description
File transfer, cross-device clipboard, device discovery and LAN PC-to-PC
clipboard sync for Xiaomi HyperConnect devices.

%prep

%install
rm -rf %{buildroot}
mkdir -p %{buildroot}/opt/hyperconnect-flutter
mkdir -p %{buildroot}/usr/bin
mkdir -p %{buildroot}/usr/share/applications
mkdir -p %{buildroot}/usr/share/icons/hicolor/256x256/apps
cp -a %{_sourcedir}/hyperconnect-flutter/. %{buildroot}/opt/hyperconnect-flutter/
ln -s /opt/hyperconnect-flutter/hyperconnect_flutter %{buildroot}/usr/bin/hyperconnect-flutter
install -m 0644 %{_sourcedir}/hyperconnect-flutter.desktop %{buildroot}/usr/share/applications/hyperconnect-flutter.desktop
install -m 0644 %{_sourcedir}/hyperconnect-flutter.png %{buildroot}/usr/share/icons/hicolor/256x256/apps/hyperconnect-flutter.png

%files
/opt/hyperconnect-flutter
/usr/bin/hyperconnect-flutter
/usr/share/applications/hyperconnect-flutter.desktop
/usr/share/icons/hicolor/256x256/apps/hyperconnect-flutter.png
SPEC
  rpmbuild -bb --define "_topdir $RPM_TOP" "$RPM_TOP/SPECS/hyperconnect-flutter.spec" >/dev/null
  RPM_FILE="$(find "$RPM_TOP/RPMS" -name 'hyperconnect-flutter-*.rpm' | head -1)"
  cp "$RPM_FILE" "$DIST/installer/hyperconnect_flutter-${VERSION}-1.x86_64.rpm"
  echo "Built rpm: $DIST/installer/hyperconnect_flutter-${VERSION}-1.x86_64.rpm"
else
  echo "rpmbuild not found; skipping .rpm" >&2
fi

ls -lh "$DIST/portable" "$DIST/installer"
