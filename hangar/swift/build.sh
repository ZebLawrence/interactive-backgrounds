#!/bin/bash
# Builds Hangar.app into ./build. Pass --install to copy it to /Applications and launch it.
#
# The first build transcodes the web version's assets for Apple GPUs (tools/prepare-assets.sh: KTX2 to ASTC,
# the models to plain GLBs) into ./assets-cache, which is git-ignored and kept between builds; it needs node,
# and the network once for three.js's Basis Universal transcoder. Later builds only check dates.
set -euo pipefail
cd "$(dirname "$0")"

tools/prepare-assets.sh

swift build -c release
APP=build/Hangar.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/assets"
cp "$(swift build -c release --show-bin-path)/Hangar" "$APP/Contents/MacOS/Hangar"
# The transcoded materials, images and models (the build tools' own files, .tools, stay behind); cloned rather
# than copied where the file system can (APFS), so 400 MB of textures cost no time and no second copy on disk.
cp -Rc assets-cache/materials assets-cache/images assets-cache/models "$APP/Contents/Resources/assets/" 2>/dev/null \
    || cp -R assets-cache/materials assets-cache/images assets-cache/models "$APP/Contents/Resources/assets/"
# The manifest (tile sizes, credits), the level, the terrain heights and the star catalogue, shared with the web version.
cp ../html/assets/manifest.json ../html/data/e1m1.json ../html/data/ground.bin ../html/data/stars.bin "$APP/Contents/Resources/"
# The area lights' lookup tables (three.js's, see tools/ltc-tables.mjs).
cp assets-cache/ltc.bin "$APP/Contents/Resources/"
# The Milky Way map every app shares (assets/sky), transcoded the same way. Without it the sky has stars only.
if ../../assets/sky/tools/prepare-macos.sh; then
    cp ../../assets/sky/build/milkyway.astc "$APP/Contents/Resources/"
else
    echo "warning: couldn't make the Milky Way map; the sky will have its stars only" >&2
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Hangar</string>
    <key>CFBundleDisplayName</key><string>Hangar</string>
    <key>CFBundleIdentifier</key><string>com.zeblawrence.hangar</string>
    <key>CFBundleExecutable</key><string>Hangar</string>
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
    pkill -x Hangar || true
    rm -rf /Applications/Hangar.app
    cp -R "$APP" /Applications/
    open /Applications/Hangar.app
    echo "Installed and launched /Applications/Hangar.app"
fi
