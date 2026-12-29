#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$ROOT_DIR/build"
DIST_DIR="$ROOT_DIR/dist"
APP_NAME="TouchVoice.app"
APP_DIR="$BUILD_DIR/$APP_NAME"
ZIP_PATH="$DIST_DIR/TouchVoice-Universal.zip"

rm -rf "$BUILD_DIR" "$DIST_DIR"
mkdir -p "$BUILD_DIR" "$DIST_DIR" "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

echo "[1/4] Generating app icon..."
swift "$ROOT_DIR/Sources/gen_icon.swift" "$BUILD_DIR/AppIcon.iconset"
iconutil -c icns "$BUILD_DIR/AppIcon.iconset" -o "$APP_DIR/Contents/Resources/AppIcon.icns"

echo "[2/4] Compiling Universal binary (arm64 + x86_64)..."
if swiftc -O -target arm64-apple-macos13.0 "$ROOT_DIR/Sources/main.swift" -o "$BUILD_DIR/TouchVoice-arm64" -framework Cocoa -framework ApplicationServices -framework IOKit && \
   swiftc -O -target x86_64-apple-macos13.0 "$ROOT_DIR/Sources/main.swift" -o "$BUILD_DIR/TouchVoice-x86_64" -framework Cocoa -framework ApplicationServices -framework IOKit; then
    lipo -create "$BUILD_DIR/TouchVoice-arm64" "$BUILD_DIR/TouchVoice-x86_64" -output "$APP_DIR/Contents/MacOS/TouchVoice"
else
    echo "Fallback: compiling native architecture only..."
    swiftc -O "$ROOT_DIR/Sources/main.swift" -o "$APP_DIR/Contents/MacOS/TouchVoice" -framework Cocoa -framework ApplicationServices -framework IOKit
fi

echo "[3/4] Assembling bundle & ad-hoc signing..."
cp "$ROOT_DIR/Resources/Info.plist" "$APP_DIR/Contents/Info.plist"
chmod +x "$APP_DIR/Contents/MacOS/TouchVoice"
codesign --force --deep --sign - "$APP_DIR"

echo "[4/4] Packaging release zip..."
ditto -c -k --sequesterRsrc --keepParent "$APP_DIR" "$ZIP_PATH"

echo "Done!"
echo "  App: $APP_DIR"
echo "  Zip: $ZIP_PATH"
file "$APP_DIR/Contents/MacOS/TouchVoice"
