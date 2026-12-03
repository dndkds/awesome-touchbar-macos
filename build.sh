#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"

SDK_PATH=$(xcrun --show-sdk-path)
APP_DIR="AwesomeTouchBar.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
BUILD_DIR=".build_clt"

rm -rf "$BUILD_DIR" "$APP_DIR"
mkdir -p "$BUILD_DIR" "$MACOS_DIR" "$RESOURCES_DIR"

echo "==> Compiling ObjCBridge..."
clang -c -O2 -fobjc-arc -isysroot "$SDK_PATH" \
    -I Sources/ObjCBridge/include \
    Sources/ObjCBridge/DFRBridge.m \
    -o "$BUILD_DIR/DFRBridge.o"

echo "==> Compiling Swift sources..."
swiftc -O -sdk "$SDK_PATH" \
    -import-objc-header Sources/ObjCBridge/include/DFRBridge.h \
    Sources/AwesomeTouchBar/Telemetry.swift \
    Sources/AwesomeTouchBar/MediaAndAudio.swift \
    Sources/AwesomeTouchBar/TouchBarController.swift \
    Sources/AwesomeTouchBar/main.swift \
    "$BUILD_DIR/DFRBridge.o" \
    -framework AppKit \
    -framework IOKit \
    -framework CoreAudio \
    -framework AudioToolbox \
    -framework CoreGraphics \
    -framework AVFoundation \
    -o "$MACOS_DIR/AwesomeTouchBar"

cp "Info.plist" "$CONTENTS_DIR/Info.plist"
if [ -f "AppIcon.icns" ]; then
    cp "AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
fi
if [ -d "PowerMode" ]; then
    cp -R "PowerMode" "$RESOURCES_DIR/PowerMode"
    chmod +x "$RESOURCES_DIR/PowerMode/apply_mode.sh" "$RESOURCES_DIR/PowerMode/mmioshift" "$RESOURCES_DIR/PowerMode/voltageshift" 2>/dev/null || true
fi
if [ -d "Vendor/Handy.app" ]; then
    cp -R "Vendor/Handy.app" "$RESOURCES_DIR/Handy.app"
fi

echo "==> Cleaning AppleDouble files & signing app bundle (ad-hoc)..."
dot_clean -m "$APP_DIR" || true
codesign --force --deep --sign - "$APP_DIR"

echo "==> Built: $(pwd)/$APP_DIR"
