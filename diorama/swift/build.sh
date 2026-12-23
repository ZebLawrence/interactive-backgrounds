#!/bin/bash
# Builds Diorama.app into ./build. Pass --install to copy it to /Applications and launch it.
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release
APP=build/Diorama.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$(swift build -c release --show-bin-path)/Diorama" "$APP/Contents/MacOS/Diorama"
# The scanned material maps (wood, leather, brushed aluminium...), shared with the web version.
cp -R ../html/assets/materials "$APP/Contents/Resources/materials"

# NSCameraUsageDescription is what lets macOS ask for the camera; without it the system kills the app the
# moment it opens one. The app is signed ad hoc with neither the sandbox nor the hardened runtime, so no camera
# entitlement is needed (com.apple.security.device.camera only applies under those).
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Diorama</string>
    <key>CFBundleDisplayName</key><string>Diorama</string>
    <key>CFBundleIdentifier</key><string>com.zeblawrence.diorama</string>
    <key>CFBundleExecutable</key><string>Diorama</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSCameraUsageDescription</key><string>Diorama follows your head with the camera so the desktop reads as a window into a box. The picture is used on this Mac only, a frame at a time, to find your eyes; nothing is recorded, stored or sent anywhere.</string>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP"
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
    pkill -x Diorama || true
    rm -rf /Applications/Diorama.app
    cp -R "$APP" /Applications/
    open /Applications/Diorama.app
    echo "Installed and launched /Applications/Diorama.app"
fi
