#!/bin/bash
# Builds EchoBar.app (Apple silicon + Intel) and wraps it in dist/EchoBar.dmg.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --arch arm64 --arch x86_64
BIN_DIR="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"

rm -rf dist
APP="dist/EchoBar.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/EchoBar" "$APP/Contents/MacOS/EchoBar"
cp Packaging/Info.plist "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

# Icons: the app icon (Finder, Launchpad, Applications) and the menu bar template image.
iconutil -c icns Packaging/Icon/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
cp Packaging/Icon/MenuBarIcon.png Packaging/Icon/MenuBarIcon@2x.png "$APP/Contents/Resources/"

# Each GitHub build gets a higher number, so EchoBar can tell when an update is newer.
BUILD="${BUILD_NUMBER:-0}"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString 1.$BUILD" "$APP/Contents/Info.plist"

# Ad-hoc signature: enough for the Mac to run it, not an Apple Developer ID.
codesign --force --sign - "$APP"
codesign --verify --verbose "$APP"

# Check the icon file holds every size macOS asks for.
iconutil -c iconset "$APP/Contents/Resources/AppIcon.icns" -o dist/icon-check.iconset
ls dist/icon-check.iconset
test "$(ls dist/icon-check.iconset | wc -l)" -eq 10
rm -rf dist/icon-check.iconset

mkdir -p dist/dmg
cp -R "$APP" dist/dmg/
ln -s /Applications dist/dmg/Applications
hdiutil create -volname EchoBar -srcfolder dist/dmg -ov -format UDZO dist/EchoBar.dmg
# The zip and version file are what EchoBar downloads when it updates itself.
ditto -c -k --keepParent "$APP" dist/EchoBar.zip
printf '{"build": %s, "version": "1.%s"}\n' "$BUILD" "$BUILD" > dist/version.json
ls -lh dist/EchoBar.dmg dist/EchoBar.zip
cat dist/version.json
