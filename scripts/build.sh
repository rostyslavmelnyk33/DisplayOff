#!/bin/bash
# Builds build/DisplayOff.app. Needs only the Xcode Command Line Tools (xcode-select --install).
set -euo pipefail
cd "$(dirname "$0")/.."

APP=build/DisplayOff.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Resources/Info.plist "$APP/Contents/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"

clang -O2 -Wall -fobjc-arc -arch arm64 -mmacosx-version-min=13.0 \
    -framework Cocoa -framework QuartzCore -framework ServiceManagement -framework IOKit \
    -o "$APP/Contents/MacOS/DisplayOff" Sources/main.m
codesign --force --sign - "$APP"
echo "Built $APP"
