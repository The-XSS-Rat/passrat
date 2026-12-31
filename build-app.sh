#!/bin/bash
# Builds PassRat for Apple silicon and Intel Macs and puts it in dist/PassRat.zip.
# With --release it also signs it as an update, which asks for Touch ID, and puts that in iCloud Drive,
# where PassRat on each Mac finds it and installs it.
set -euo pipefail
cd "$(dirname "$0")"
VERSION=0.20.0
BUILD=27 # must go up with every release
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
<key>CFBundleVersion</key><string>$BUILD</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSCameraUsageDescription</key><string>PassRat reads the QR code that your authenticator app or a website shows. It keeps no pictures.</string>
</dict></plist>
P
# The same certificate every time keeps the page-filling permission across updates.
ID=$(security find-identity -v -p codesigning | awk '/Developer ID Application|Apple Development/{print $2; exit}')
[ -n "$ID" ] || { echo "No signing certificate on this Mac."; exit 1; }
# Without this right macOS never lets the app use the camera, which reads QR codes.
cat > "$WORK/rights.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.device.camera</key><true/></dict></plist>
P
codesign --force --options runtime --entitlements "$WORK/rights.plist" --sign "$ID" "$APP"
codesign --verify --strict --deep "$APP"
rm -f dist/PassRat.zip
ditto -c -k --norsrc --noextattr --noacl --keepParent "$APP" dist/PassRat.zip
echo "Built dist/PassRat.zip ($VERSION)"
[ "${1:-}" = --release ] || exit 0
swift build -c release --product passrat-release
FOLDER="$HOME/Library/Mobile Documents/com~apple~CloudDocs/PassRat"
"$(swift build -c release --show-bin-path)/passrat-release" sign dist/PassRat.zip "$BUILD" "$VERSION" "$WORK/update.zip"
mkdir -p "$FOLDER"
mv "$WORK/update.zip" "$FOLDER/PassRat Update.zip"
echo "Released $VERSION. Each Mac installs it when PassRat is running and not in use."
