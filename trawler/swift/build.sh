#!/bin/bash
# Builds Trawler.app into ./build. Pass --install to copy it to /Applications and launch it.
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release
APP=build/Trawler.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$(swift build -c release --show-bin-path)/Trawler" "$APP/Contents/MacOS/Trawler"
# The scanned materials, the props, the satellite tiles and the moon maps, shared with the web version
# (trawler/html/assets is the only copy in the repository). The .check/.mask pictures are the asset
# tools' own working files and are not shipped.
rsync -a --exclude '*.check.jpg' --exclude '*.mask.jpg' ../html/assets "$APP/Contents/Resources/"
# The real night sky (assets/sky): the Milky Way map transcoded for Apple GPUs, and Hangar's star catalogue.
# Without them the app has a sun and a moon and no stars.
if ../../assets/sky/tools/prepare-macos.sh; then
    cp ../../assets/sky/build/milkyway.astc ../../hangar/html/data/stars.bin "$APP/Contents/Resources/"
else
    echo "warning: couldn't make the real sky's Milky Way map; the app will have no Milky Way" >&2
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Trawler</string>
    <key>CFBundleDisplayName</key><string>Trawler</string>
    <key>CFBundleIdentifier</key><string>com.zeblawrence.trawler</string>
    <key>CFBundleExecutable</key><string>Trawler</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP"
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
    pkill -x Trawler || true
    rm -rf /Applications/Trawler.app
    cp -R "$APP" /Applications/
    open /Applications/Trawler.app
    echo "Installed and launched /Applications/Trawler.app"
fi
