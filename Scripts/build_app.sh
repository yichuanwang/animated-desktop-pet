#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_NAME="ZhumiPet"
DISPLAY_NAME="猪咪"
BUILD_DIR="$PROJECT_DIR/Build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
ICON_SRC="$PROJECT_DIR/Sources/ZhumiPet/Resources/Sprites/default/idle.png"

cd "$PROJECT_DIR"

echo "==> Building $APP_NAME (release)..."
swift build -c release

BIN_PATH="$PROJECT_DIR/.build/release/$APP_NAME"
if [[ ! -f "$BIN_PATH" ]]; then
  echo "ERROR: Binary not found at $BIN_PATH" >&2
  exit 1
fi

echo "==> Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources/Sprites"

cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
rm -rf "$APP_BUNDLE/Contents/Resources/Sprites" "$APP_BUNDLE/Contents/Resources/Clips" "$APP_BUNDLE/Contents/Resources/Sounds"
cp -R "$PROJECT_DIR/Sources/ZhumiPet/Resources/Sprites" "$APP_BUNDLE/Contents/Resources/Sprites"
if [[ -d "$PROJECT_DIR/Sources/ZhumiPet/Resources/Clips" ]]; then
  cp -R "$PROJECT_DIR/Sources/ZhumiPet/Resources/Clips" "$APP_BUNDLE/Contents/Resources/Clips"
fi
if [[ -d "$PROJECT_DIR/Sources/ZhumiPet/Resources/Sounds" ]]; then
  cp -R "$PROJECT_DIR/Sources/ZhumiPet/Resources/Sounds" "$APP_BUNDLE/Contents/Resources/Sounds"
fi

# Generate cute rounded-card AppIcon.icns from Zhumi's idle sprite
ICONSET_DIR="$BUILD_DIR/AppIcon.iconset"
rm -rf "$ICONSET_DIR"
mkdir -p "$ICONSET_DIR"

swift - "$ICON_SRC" "$BUILD_DIR/AppIcon1024.png" <<'SWIFT'
import AppKit

let src = CommandLine.arguments[1]
let dst = CommandLine.arguments[2]
let size: CGFloat = 1024
let img = NSImage(size: NSSize(width: size, height: size))
img.lockFocus()

let rect = NSRect(x: 80, y: 80, width: size - 160, height: size - 160)
let path = NSBezierPath(roundedRect: rect, xRadius: 196, yRadius: 196)
let grad = NSGradient(
    starting: NSColor(calibratedRed: 0.99, green: 0.96, blue: 0.92, alpha: 1.0),
    ending: NSColor(calibratedRed: 0.95, green: 0.89, blue: 0.84, alpha: 1.0)
)
grad?.draw(in: path, angle: -90)

NSColor(calibratedWhite: 0.84, alpha: 0.6).setStroke()
path.lineWidth = 6
path.stroke()

if let cat = NSImage(contentsOfFile: src) {
    // Preserve 1.5:1 aspect ratio so the seated cat centered inside 768x512 never squashes!
    let targetH: CGFloat = size - 240
    let aspect = cat.size.width / max(1, cat.size.height)
    let targetW = targetH * aspect
    let drawRect = NSRect(
        x: (size - targetW) * 0.5,
        y: 115,
        width: targetW,
        height: targetH
    )
    path.addClip()
    cat.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
}
img.unlockFocus()

if let tiff = img.tiffRepresentation,
   let rep = NSBitmapImageRep(data: tiff),
   let png = rep.representation(using: .png, properties: [:]) {
    try png.write(to: URL(fileURLWithPath: dst))
}
SWIFT

for sz in 16 32 128 256 512; do
  sips -z $sz $sz "$BUILD_DIR/AppIcon1024.png" --out "$ICONSET_DIR/icon_${sz}x${sz}.png" >/dev/null
  dbl=$((sz * 2))
  sips -z $dbl $dbl "$BUILD_DIR/AppIcon1024.png" --out "$ICONSET_DIR/icon_${sz}x${sz}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET_DIR" -o "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET_DIR" "$BUILD_DIR/AppIcon1024.png"

cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>$DISPLAY_NAME</string>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.personal.ZhumiPet</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>$DISPLAY_NAME</string>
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
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

# Ad-hoc sign so macOS launches smoothly
codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null 2>&1 || true

echo "==> Done! App bundle created at: $APP_BUNDLE"
