#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Direct"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RESOURCES_DIR="$CONTENTS/Resources"

echo "==> Compiling $APP_NAME (release, arm64) with swiftc..."
cd "$ROOT_DIR"
mkdir -p "$BUILD_DIR"

SWIFT_FILES=()
while IFS= read -r f; do
  SWIFT_FILES+=("$f")
done < <(find "$ROOT_DIR/Sources/Direct" -name '*.swift' | sort)

SDK_PATH="$(xcrun --show-sdk-path)"

swiftc \
  -O \
  -parse-as-library \
  -swift-version 5 \
  -target arm64-apple-macosx14.0 \
  -sdk "$SDK_PATH" \
  -module-cache-path "/tmp/direct-swift-module-cache" \
  -framework AppKit \
  -framework ApplicationServices \
  -framework AVFoundation \
  -framework Carbon \
  -framework CoreGraphics \
  -framework CoreImage \
  -framework CryptoKit \
  -framework ImageIO \
  -framework Network \
  -framework ScreenCaptureKit \
  -framework Speech \
  -framework SwiftUI \
  -framework UniformTypeIdentifiers \
  -framework Vision \
  "${SWIFT_FILES[@]}" \
  -o "$BUILD_DIR/$APP_NAME"

echo "==> Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
mv "$BUILD_DIR/$APP_NAME" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"

# Generate a valid native macOS AppIcon.icns directly (no flaky iconutil errors)
python3 - "$RESOURCES_DIR/AppIcon.icns" << 'PYEOF'
import sys, io, struct
from PIL import Image, ImageDraw

out_icns = sys.argv[1]
size = 1024
img = Image.new("RGBA", (size, size), (0, 0, 0, 0))
draw = ImageDraw.Draw(img)

# Rounded dark slate squircle background
pad = 64
draw.rounded_rectangle([pad, pad, size - pad, size - pad], radius=210, fill=(14, 18, 30, 255))

# Subtle cyan glow rings
draw.ellipse([190, 190, size - 190, size - 190], outline=(56, 189, 248, 95), width=28)
draw.ellipse([265, 265, size - 265, size - 265], outline=(45, 212, 191, 140), width=18)

# Teardrop ("The Drop") emblem
drop_poly = [(512, 235), (685, 540), (512, 760), (339, 540)]
draw.polygon(drop_poly, fill=(56, 189, 248, 255))
draw.ellipse([338, 430, 686, 778], fill=(56, 189, 248, 255))
# Inner specular highlight
draw.ellipse([415, 485, 515, 585], fill=(224, 242, 254, 190))

chunks = []
for ostype, dim in [(b"ic07", 128), (b"ic08", 256), (b"ic09", 512), (b"ic10", 1024)]:
    buf = io.BytesIO()
    img.resize((dim, dim), Image.Resampling.LANCZOS).save(buf, format="PNG")
    png_bytes = buf.getvalue()
    chunks.append(ostype + struct.pack(">I", len(png_bytes) + 8) + png_bytes)

body = b"".join(chunks)
with open(out_icns, "wb") as f:
    f.write(b"icns" + struct.pack(">I", len(body) + 8) + body)
PYEOF

cat > "$CONTENTS/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>Direct</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.direct.macos</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Direct</string>
    <key>CFBundleDisplayName</key>
    <string>Direct</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Direct uses your microphone for voice commands when you press Control-Space or enable Live mode.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>Direct transcribes your spoken instructions into desktop actions.</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>Direct interacts with macOS apps on your behalf when you request a task.</string>
</dict>
</plist>
PLIST

SIGN_ID="${DIRECT_SIGN_IDENTITY:--}"
echo "==> Signing $APP_BUNDLE (identity: $SIGN_ID)..."
codesign --force --deep --sign "$SIGN_ID" "$APP_BUNDLE" >/dev/null 2>&1 || true

echo "==> Built: $APP_BUNDLE"
