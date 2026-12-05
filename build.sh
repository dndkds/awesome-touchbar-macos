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
    Sources/AwesomeTouchBar/SystemAudio.swift \
    Sources/AwesomeTouchBar/TouchBarController.swift \
    Sources/AwesomeTouchBar/PowerMode.swift \
    Sources/AwesomeTouchBar/main.swift \
    "$BUILD_DIR/DFRBridge.o" \
    -framework AppKit \
    -framework IOKit \
    -framework CoreAudio \
    -framework AudioToolbox \
    -framework CoreGraphics \
    -o "$MACOS_DIR/AwesomeTouchBar"

cp "Info.plist" "$CONTENTS_DIR/Info.plist"
if [ -f "AppIcon.icns" ]; then
    cp "AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
fi
echo "==> Packaging Power Mode..."
POWER_RESOURCES="$RESOURCES_DIR/PowerMode"
mkdir -p "$POWER_RESOURCES"
cp PowerMode/apply_mode.sh PowerMode/install_helper.sh PowerMode/configure.command \
    PowerMode/com.arthur.AwesomeTouchBar.ThermalController.plist \
    PowerMode/com.arthur.AwesomeTouchBar.ThermalWatchdog.plist "$POWER_RESOURCES/"
if [[ "$(uname -m)" == x86_64 ]]; then
    clang++ -std=c++11 -O2 -Wall -Wextra -isysroot "$SDK_PATH" PowerMode/mmioshift.mm \
        -framework IOKit -framework CoreFoundation -o "$POWER_RESOURCES/mmioshift"
    swiftc -O -sdk "$SDK_PATH" -import-objc-header Sources/ObjCBridge/include/DFRBridge.h \
        PowerMode/ThermalPolicy.swift PowerMode/Controller/main.swift "$BUILD_DIR/DFRBridge.o" \
        -framework AppKit -framework IOKit -o "$POWER_RESOURCES/thermal-controller"
    cp -RX PowerMode/MMIOShift.kext PowerMode/VoltageShift.kext "$POWER_RESOURCES/"
fi
echo "==> Cleaning AppleDouble files & signing app bundle (ad-hoc)..."
dot_clean -m "$APP_DIR" || true
codesign --force --sign - "$APP_DIR"

echo "==> Built: $(pwd)/$APP_DIR"
