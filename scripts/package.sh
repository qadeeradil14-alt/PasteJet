#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --arch arm64 --arch x86_64
binary_dir="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"
bundle="dist/PasteJet.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp "$binary_dir/PasteJet" "$bundle/Contents/MacOS/PasteJet"
cp Info.plist "$bundle/Contents/Info.plist"
iconutil -c icns PasteJet.iconset -o "$bundle/Contents/Resources/AppIcon.icns"
if security find-identity -v -p codesigning 2>/dev/null | grep -q "Developer ID Application: Abdul Adil (4AJ8TH5QF7)"; then
    codesign --force --deep --options runtime --timestamp --sign "Developer ID Application: Abdul Adil (4AJ8TH5QF7)" "$bundle"
else
    codesign --force --deep --sign - "$bundle"
fi
codesign --verify --deep --strict "$bundle"
