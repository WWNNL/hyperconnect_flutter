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
if ! command -v rpmbuild >/dev/null 2>&1; then
  echo "rpmbuild not found; skipping .rpm" >&2
  exit 0
fi

mkdir -p "$DIST/installer"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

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
Version:        ${PACKAGE_VERSION}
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
rpmbuild --version
rpmbuild -bb --define "_topdir $RPM_TOP" "$RPM_TOP/SPECS/hyperconnect-flutter.spec" >/dev/null
RPM_FILE="$(find "$RPM_TOP/RPMS" -name 'hyperconnect-flutter-*.rpm' | head -1)"
RPM_NAME="hyperconnect_flutter-${PACKAGE_VERSION}-linux-x86_64.rpm"
cp "$RPM_FILE" "$DIST/installer/$RPM_NAME"
echo "Built rpm: $DIST/installer/$RPM_NAME"
