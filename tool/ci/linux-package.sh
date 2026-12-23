#!/usr/bin/env bash
set -euo pipefail
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
install -d "$root/DEBIAN" "$root/opt/sableen" "$root/usr/bin" "$root/usr/share/applications"
cp -a build/linux/x64/release/bundle/. "$root/opt/sableen/"
install -Dm644 assets/brand/sableen.svg "$root/usr/share/icons/hicolor/scalable/apps/sableen.svg"
ln -s /opt/sableen/sableen "$root/usr/bin/sableen"
cat > "$root/DEBIAN/control" <<EOF
Package: sableen
Version: $APP_VERSION
Architecture: amd64
Maintainer: Sableen contributors
Depends: libgtk-3-0t64, libmpv2, libepoxy0, libegl1, libgles2, libstdc++6, libc6 (>= 2.39)
Description: Sableen short drama player
EOF
cat > "$root/usr/share/applications/sableen.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Sableen
Exec=/usr/bin/sableen
Icon=sableen
Categories=AudioVideo;Player;
EOF
mkdir -p dist
sableen-ci verify-assets "$root/opt/sableen/data/flutter_assets"
dpkg-deb --build --root-owner-group "$root" dist/Sableen-ubuntu24-amd64.deb
