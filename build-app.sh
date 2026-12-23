#!/bin/bash
# Builds PassRat for Apple silicon and Intel Macs and puts it in dist/PassRat.dmg.
set -euo pipefail
cd "$(dirname "$0")"
VERSION=0.4.0
swift build -c release --arch arm64 --arch x86_64 --product PassRat
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
APP="$WORK/PassRat/PassRat.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" dist
cp "$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/PassRat" "$APP/Contents/MacOS/PassRat"
cp -R extension "$APP/Contents/Resources/extension"
swift Tools/icon.swift "$WORK/PassRat.iconset"
iconutil -c icns "$WORK/PassRat.iconset" -o "$APP/Contents/Resources/PassRat.icns"
cat > "$APP/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.thexssrat.passrat</string>
<key>CFBundleName</key><string>PassRat</string>
<key>CFBundleExecutable</key><string>PassRat</string>
<key>CFBundleIconFile</key><string>PassRat</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>5</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
</dict></plist>
P
# The same certificate every time keeps the page-filling permission across updates.
ID=$(security find-identity -v -p codesigning | awk '/Developer ID Application|Apple Development/{print $2; exit}')
[ -n "$ID" ] || { echo "No signing certificate on this Mac."; exit 1; }
codesign --force --options runtime --sign "$ID" "$APP"
codesign --verify --strict --deep "$APP"
ln -s /Applications "$WORK/PassRat/Applications"
rm -f dist/PassRat.dmg
hdiutil create -quiet -volname PassRat -srcfolder "$WORK/PassRat" -format UDZO dist/PassRat.dmg
echo "Built dist/PassRat.dmg ($VERSION)"
