#!/bin/sh
# Builds build/Touchbar Antigravity.app
set -e
cd "$(dirname "$0")"
APP="build/Touchbar Antigravity.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -o "$APP/Contents/MacOS/TouchbarAntigravity" Sources/*.swift -framework Cocoa -lsqlite3

# Generate Gemini Antigravity AppIcon.icns
swift scripts/make-icon.swift "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Touchbar Antigravity</string>
  <key>CFBundleDisplayName</key><string>Touchbar Antigravity</string>
  <key>CFBundleIdentifier</key><string>com.touchbarantigravity.app</string>
  <key>CFBundleExecutable</key><string>TouchbarAntigravity</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>10.15</string>
</dict></plist>
PLIST
codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "Built $APP"
