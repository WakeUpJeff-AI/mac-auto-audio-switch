#!/bin/zsh
# Builds "Auto Audio Switch.app" into ./build. Needs Apple's command line tools
# (run `xcode-select --install` once if `swiftc` is missing).
#
#   ./build.sh              build for this Mac
#   UNIVERSAL=1 ./build.sh  build for both Apple Silicon and Intel Macs
set -euo pipefail
cd "${0:A:h}"

VERSION="1.0.1"
APP="build/Auto Audio Switch.app"
BIN="$APP/Contents/MacOS/AutoAudioSwitch"
FRAMEWORKS=(-framework AppKit -framework AudioToolbox -framework CoreAudio -framework IOKit -framework ServiceManagement)

if ! command -v swiftc >/dev/null; then
  echo "swiftc not found. Run this once, then try again:  xcode-select --install" >&2
  exit 1
fi

rm -rf build && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

if [[ "${UNIVERSAL:-0}" == "1" ]]; then
  swiftc -O main.swift -target arm64-apple-macos13.0 -o build/arm64 $FRAMEWORKS
  swiftc -O main.swift -target x86_64-apple-macos13.0 -o build/x86_64 $FRAMEWORKS
  lipo -create build/arm64 build/x86_64 -output "$BIN"
  rm build/arm64 build/x86_64
else
  swiftc -O main.swift -o "$BIN" $FRAMEWORKS
fi

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Auto Audio Switch</string>
  <key>CFBundleDisplayName</key><string>Auto Audio Switch</string>
  <key>CFBundleIdentifier</key><string>io.github.wakeupjeff-ai.auto-audio-switch</string>
  <key>CFBundleExecutable</key><string>AutoAudioSwitch</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
EOF

# Ad-hoc signature: enough to run on the Mac that built it. There is no Apple Developer ID.
codesign --force --sign - "$APP"
echo "Built: $APP"
