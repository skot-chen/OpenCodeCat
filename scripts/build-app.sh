#!/bin/bash
# Build UsageCat.app and UsageCat-macOS-arm64.dmg into dist/.
# Run on a Mac (Apple Silicon) with Xcode command line tools: ./scripts/build-app.sh
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --arch arm64
BIN="$(swift build -c release --arch arm64 --show-bin-path)/UsageCat"

APP=dist/UsageCat.app
rm -rf dist && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/UsageCat"
cp Info.plist "$APP/Contents/Info.plist"
cp Resources/UsageCat.icns "$APP/Contents/Resources/"
cp Sources/opencode-usage-widget/CatFrames/frame*.png "$APP/Contents/Resources/"
# ad-hoc signature: required for Apple Silicon to run the binary at all
codesign --force --deep --sign - "$APP"

STAGE=dist/dmg
mkdir -p "$STAGE" && cp -R "$APP" "$STAGE/" && ln -s /Applications "$STAGE/Applications"
hdiutil create -volname UsageCat -srcfolder "$STAGE" -ov -format UDZO dist/UsageCat-macOS-arm64.dmg
rm -rf "$STAGE"
echo "built dist/UsageCat-macOS-arm64.dmg"
