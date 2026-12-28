#!/bin/bash
# Builds MenuStats.app and installs it in ~/Applications.
set -euo pipefail
cd "$(dirname "$0")"

APP="$HOME/Applications/MenuStats.app"
rm -rf build
mkdir -p build/MenuStats.app/Contents/{MacOS,Resources}
cp AppIcon.icns build/MenuStats.app/Contents/Resources/

swiftc -O -target "$(uname -m)-apple-macos13.0" main.swift -o build/MenuStats.app/Contents/MacOS/MenuStats

cat > build/MenuStats.app/Contents/Info.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>com.adilkhali.MenuStats</string>
    <key>CFBundleName</key><string>MenuStats</string>
    <key>CFBundleExecutable</key><string>MenuStats</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST

codesign --force --sign - build/MenuStats.app

pkill -x MenuStats || true # quit the old copy before replacing it
mkdir -p "$HOME/Applications"
rm -rf "$APP"
mv build/MenuStats.app "$APP"
rm -rf build
echo "Installed $APP"
