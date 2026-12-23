#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
BUILD_DIR="$(mktemp -d /tmp/stormwatch-build.XXXXXX)"
trap 'rm -rf "$BUILD_DIR"' EXIT
APP="$BUILD_DIR/StormWatch.app"
mkdir -p "$APP/Contents/MacOS" .build/modulecache dist
swiftc -module-cache-path "$PWD/.build/modulecache" -swift-version 5 -O -target "$(uname -m)-apple-macos13.0" Sources/Core.swift Sources/StormWatch.swift -o "$APP/Contents/MacOS/StormWatch"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.stormwatch.mac</string>
<key>CFBundleName</key><string>StormWatch</string>
<key>CFBundleDisplayName</key><string>StormWatch</string>
<key>CFBundleExecutable</key><string>StormWatch</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSUIElement</key><true/>
<key>NSLocalNetworkUsageDescription</key><string>StormWatch communicates with your Philips Hue Bridge to blink selected lights when an NWS tornado warning is issued.</string>
</dict></plist>
PLIST
xattr -cr "$APP"
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
ditto --norsrc --noextattr --noqtn -c -k --keepParent "$APP" "dist/StormWatch-macOS-$(uname -m).zip"
echo "Built dist/StormWatch-macOS-$(uname -m).zip"
