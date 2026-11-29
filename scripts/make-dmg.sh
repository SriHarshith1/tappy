#!/usr/bin/env bash
# Builds Tappy for the Mac and packs it into a small .dmg: build/Tappy.dmg
# The speech model is not inside: Tappy downloads Whisper small.en (218 MB) on first use.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
VERSION="${VERSION:-0.1.0}"
OUT=build
APP="$OUT/Tappy.app"

swift build -c release --product TappyMac
rm -rf "$APP" "$OUT/dmg" "$OUT/Tappy.dmg"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$OUT/dmg"
cp .build/release/TappyMac "$APP/Contents/MacOS/Tappy"

# Icon: the Pip logo on a rounded square, all sizes macOS asks for.
ICONSET="$OUT/AppIcon.iconset"; rm -rf "$ICONSET"; mkdir -p "$ICONSET"
python3 -I scripts/make-icon.py --mac "$OUT/mac-icon.png" >/dev/null
for size in 16 32 128 256 512; do
  sips -z $size $size "$OUT/mac-icon.png" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  sips -z $((size * 2)) $((size * 2)) "$OUT/mac-icon.png" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>Tappy</string>
  <key>CFBundleIdentifier</key><string>com.example.tappy.mac</string>
  <key>CFBundleName</key><string>Tappy</string>
  <key>CFBundleDisplayName</key><string>Tappy</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Tappy listens when you press Talk or ⌥Space, and turns your speech into text on this Mac.</string>
  <key>NSHumanReadableCopyright</key><string>Speech: OpenAI Whisper (MIT) via WhisperKit (MIT). Decisions: Kev 0.8B (Apache 2.0).</string>
</dict></plist>
PLIST

codesign --force --deep --sign - "$APP"     # ad-hoc: enough to run on this Mac
cp -R "$APP" "$OUT/dmg/"
ln -s /Applications "$OUT/dmg/Applications"
hdiutil create -volname Tappy -srcfolder "$OUT/dmg" -ov -format UDZO "$OUT/Tappy.dmg" >/dev/null
rm -rf "$OUT/dmg" "$ICONSET"
echo "built $OUT/Tappy.dmg ($(du -h "$OUT/Tappy.dmg" | cut -f1))"
