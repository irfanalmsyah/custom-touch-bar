#!/bin/sh
set -e
cd "$(dirname "$0")"
A="Custom Touch Bar.app/Contents"
mkdir -p "$A"/MacOS
swiftc -O -target arm64-apple-macos14 main.swift -o "$A"/MacOS/CustomTouchBar
cat > "$A"/Info.plist <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.customtouchbar</string>
<key>CFBundleName</key><string>Custom Touch Bar</string>
<key>CFBundleExecutable</key><string>CustomTouchBar</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
<key>NSAppleEventsUsageDescription</key><string>Reads the current Spotify song to show its lyrics.</string>
</dict></plist>
P
codesign --force --sign - "Custom Touch Bar.app"
