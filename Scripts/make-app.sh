#!/bin/bash
# Assembles "DnD Listener.app" from the SwiftPM build — no Xcode required.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product DnDListenerApp

APP="dist/DnD Listener.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>DnD Listener</string>
    <key>CFBundleDisplayName</key>
    <string>D&amp;D Listener</string>
    <key>CFBundleIdentifier</key>
    <string>dev.esmanhoto.dnd-listener</string>
    <key>CFBundleExecutable</key>
    <string>DnDListenerApp</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>D&amp;D Listener records your tabletop sessions so it can transcribe them on this Mac.</string>
</dict>
</plist>
PLIST

cp .build/release/DnDListenerApp "$APP/Contents/MacOS/DnDListenerApp"
codesign --force --sign - "$APP"
echo "Built $APP"
