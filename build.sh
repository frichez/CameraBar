#!/bin/sh
# Builds build/CameraBar.app (100% Swift; libusb from Homebrew). Pass --run to (re)launch it afterwards.
set -eu
cd "$(dirname "$0")"
APP=build/CameraBar.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macos26.0 \
    -I Sources/CLibUSB -Xcc -I/opt/homebrew/include/libusb-1.0 -L/opt/homebrew/lib \
    Sources/*.swift -o "$APP/Contents/MacOS/CameraBar"
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
echo "Built $APP"
if [ "${1:-}" = "--run" ]; then
    pkill -x CameraBar 2>/dev/null || true
    open "$APP"
fi
