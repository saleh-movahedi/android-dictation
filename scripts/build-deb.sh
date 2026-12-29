#!/usr/bin/env bash
# Build the Linux app and pack it into a .deb file.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
version="$(sed -n 's/^version: //p' "$root/app/pubspec.yaml" | cut -d+ -f1 | tr -d ' ')"
export PUB_HOSTED_URL="${PUB_HOSTED_URL:-https://pub.flutter-io.cn}"

"$root/scripts/build-app.sh"

bundle="$root/app/build/linux/x64/release/bundle"
stage="$root/build/deb/system-dictation"
deb="$root/build/system-dictation_${version}_amd64.deb"

rm -rf "$stage"
mkdir -p "$stage/DEBIAN" \
         "$stage/opt/system-dictation" \
         "$stage/usr/bin" \
         "$stage/usr/share/applications" \
         "$stage/usr/share/icons/hicolor/512x512/apps" \
         "$stage/usr/share/icons/hicolor/256x256/apps" \
         "$stage/usr/share/doc/system-dictation"

cp -r "$bundle/data" "$bundle/lib" "$bundle/system_dictation" "$stage/opt/system-dictation/"
cp "$bundle/libdictation.so" "$stage/opt/system-dictation/libdictation.so"
cp "$bundle/dictate" "$stage/opt/system-dictation/dictate"
chmod 755 "$stage/opt/system-dictation/system_dictation" "$stage/opt/system-dictation/dictate"

install -m644 "$root/packaging/system-dictation.desktop" \
    "$stage/usr/share/applications/system-dictation.desktop"
install -m644 "$root/packaging/system-dictation-512.png" \
    "$stage/usr/share/icons/hicolor/512x512/apps/system-dictation.png"
install -m644 "$root/packaging/system-dictation-256.png" \
    "$stage/usr/share/icons/hicolor/256x256/apps/system-dictation.png"
ln -sf /opt/system-dictation/dictate "$stage/usr/bin/dictate"

install -m644 "$root/LICENSE" "$stage/usr/share/doc/system-dictation/copyright"
install -m644 "$root/app/assets/fonts/OFL.txt" \
    "$stage/usr/share/doc/system-dictation/OFL-Vazirmatn.txt"

cat > "$stage/DEBIAN/control" <<EOF
Package: system-dictation
Version: $version
Section: utils
Priority: optional
Architecture: amd64
Maintainer: system-dictation <noreply@example.com>
Depends: libgtk-3-0 | libgtk-3-0t64, ffmpeg, alsa-utils
Recommends: gnome-shell
Installed-Size: $(du -sk "$stage" | cut -f1)
Description: Offline speech-to-text dictation (Persian first)
 Local dictation on the tinyasr engine. The app downloads the language
 model once and works without internet. It has a global shortcut, an
 editable transcript and a history. The dictate command line tool is
 included.
EOF

cat > "$stage/DEBIAN/postinst" <<'EOF'
#!/bin/sh
set -e
if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database -q /usr/share/applications || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor || true
fi
exit 0
EOF
chmod 0755 "$stage/DEBIAN/postinst"

mkdir -p "$root/build"
find "$stage" -type d -exec chmod 0755 {} +
find "$stage" -type f -exec chmod 0644 {} +
chmod 0755 "$stage/opt/system-dictation/system_dictation" "$stage/opt/system-dictation/dictate" \
    "$stage/DEBIAN/postinst"
dpkg-deb --root-owner-group --build "$stage" "$deb"
echo "built: $deb"
dpkg-deb -I "$deb" | sed -n '1,20p'
