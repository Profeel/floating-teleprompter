#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_NAME="FloatingTeleprompter.app"
APP_DIR="$DIST_DIR/$APP_NAME"
VERSION="${VERSION:-1.0.0}"

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

cat > "$APP_DIR/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>FloatingTeleprompter</string>
  <key>CFBundleIdentifier</key>
  <string>io.github.profeel.floating-teleprompter</string>
  <key>CFBundleName</key>
  <string>FloatingTeleprompter</string>
  <key>CFBundleDisplayName</key>
  <string>悬浮提词器</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key>
  <string>15.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSCameraUsageDescription</key>
  <string>悬浮提词器需要使用摄像头进行提词预览与录像。</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>悬浮提词器需要使用麦克风，实时识别您当前念到的台词并自动滚动。</string>
  <key>NSSpeechRecognitionUsageDescription</key>
  <string>悬浮提词器需要使用本地语音识别，实时定位您念到的台词位置。</string>
</dict>
</plist>
EOF

cp "$ROOT_DIR/src/ui.html" "$APP_DIR/Contents/Resources/ui.html"
cp "$ROOT_DIR/src/sample_script.txt" "$APP_DIR/Contents/Resources/sample_script.txt"

echo "[1/3] Compiling Swift binary..."
swiftc -O \
  -framework Cocoa \
  -framework WebKit \
  -framework Speech \
  -framework AVFoundation \
  -framework CoreAudio \
  -framework AudioToolbox \
  -framework CoreMedia \
  "$ROOT_DIR/src/Teleprompter.swift" \
  -o "$APP_DIR/Contents/MacOS/FloatingTeleprompter"

echo "[2/3] Ad-hoc signing app bundle..."
codesign --force --deep --sign - "$APP_DIR"

if [[ "${1:-}" == "--release" ]]; then
  ARCH="$(uname -m)"
  ZIP_PATH="$DIST_DIR/FloatingTeleprompter-v${VERSION}-macOS-${ARCH}.zip"
  echo "[3/3] Packaging release archive: $ZIP_PATH"
  rm -f "$ZIP_PATH"
  (cd "$DIST_DIR" && ditto -c -k --sequesterRsrc --keepParent "$APP_NAME" "$(basename "$ZIP_PATH")")
  echo "[DONE] Release zip ready: $ZIP_PATH"
else
  echo "[3/3] Done! App bundle ready: $APP_DIR"
  echo "Run: open \"$APP_DIR\""
fi
