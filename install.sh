#!/bin/bash
# Builds PassRat on this Mac, puts it in ~/Applications and connects it to Claude Code.
# Also sets up the Chrome extension folder. Use --no-connect to only build and install the app.
set -euo pipefail
cd "$(dirname "$0")"
command -v swift >/dev/null || { echo "Run 'xcode-select --install' first, then try again."; exit 1; }
swift build -c release --product PassRat
APP="$HOME/Applications/PassRat.app"
NEW="$(mktemp -d)/PassRat.app"
mkdir -p "$NEW/Contents/MacOS" "$HOME/Applications"
cp "$(swift build -c release --show-bin-path)/PassRat" "$NEW/Contents/MacOS/PassRat"
cat > "$NEW/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.thexssrat.passrat</string>
<key>CFBundleName</key><string>PassRat</string>
<key>CFBundleExecutable</key><string>PassRat</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.3.0</string>
<key>CFBundleVersion</key><string>4</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
</dict></plist>
P
# A developer certificate keeps the page-filling permission across rebuilds. Without one the app still works.
ID=$(security find-identity -v -p codesigning | awk '/Apple Development/{print $2; exit}')
codesign --force --options runtime --sign "${ID:--}" "$NEW"
codesign --verify --strict "$NEW"
pkill -x PassRat 2>/dev/null || true
rm -rf "$APP"; mv "$NEW" "$APP"
echo "Installed $APP"
if [ "${1:-}" != "--no-connect" ]; then
  # Lets the PassRat extension, and only that one, start the app's Chrome connection.
  EXT="$HOME/Applications/PassRat Chrome Extension"
  rm -rf "$EXT"; cp -R extension "$EXT"
  HOSTS="$HOME/Library/Application Support/Google/Chrome/NativeMessagingHosts"
  mkdir -p "$HOSTS"
  cat > "$HOSTS/com.thexssrat.passrat.json" <<J
{"name": "com.thexssrat.passrat", "description": "PassRat", "type": "stdio",
 "path": "$APP/Contents/MacOS/PassRat", "allowed_origins": ["chrome-extension://ohfjiaiiepdidgibfijgkmmdipomolhb/"]}
J
  echo "Chrome extension folder: $EXT"
  open "$APP"
  if command -v claude >/dev/null; then
    claude mcp remove passrat -s user >/dev/null 2>&1 || true
    claude mcp add passrat -s user -- "$APP/Contents/MacOS/PassRat" mcp
  else echo "Claude Code was not found. Use 'Copy Claude Connect Command' in the PassRat menu."; fi
fi
