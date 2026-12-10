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

# Ad-hoc signature: enough for the Mac to run it, not an Apple Developer ID.
codesign --force --sign - "$APP"
codesign --verify --verbose "$APP"

mkdir -p dist/dmg
cp -R "$APP" dist/dmg/
ln -s /Applications dist/dmg/Applications
hdiutil create -volname EchoBar -srcfolder dist/dmg -ov -format UDZO dist/EchoBar.dmg
ls -lh dist/EchoBar.dmg
