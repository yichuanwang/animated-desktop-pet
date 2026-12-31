#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BIN_NAME="PawMate"
APP_NAME="PawMate"
DISPLAY_NAME="萌爪桌宠"
BUNDLE_ID="com.personal.PawMate"
BUILD_DIR="$PROJECT_DIR/Build"

UNIVERSAL=0
GUEST_ONLY=0
MAKE_DMG=0
VERSION="1.6.8"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --universal)
      UNIVERSAL=1
      shift
      ;;
    --guest-only)
      GUEST_ONLY=1
      shift
      ;;
    --dmg)
      MAKE_DMG=1
      shift
      ;;
    --version)
      VERSION="$2"
      shift 2
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

if [[ "$GUEST_ONLY" -eq 1 ]]; then
  APP_NAME="PawMateGuest"
  DISPLAY_NAME="萌爪串门版"
  BUNDLE_ID="com.personal.PawMate.Guest"
fi
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"

cd "$PROJECT_DIR"

if [[ "$UNIVERSAL" -eq 1 ]]; then
  echo "==> Building $APP_NAME $VERSION (universal: arm64 + x86_64)..."
  swift build -c release --triple arm64-apple-macosx
  swift build -c release --triple x86_64-apple-macosx
  ARM_BIN="$PROJECT_DIR/.build/arm64-apple-macosx/release/$BIN_NAME"
  X86_BIN="$PROJECT_DIR/.build/x86_64-apple-macosx/release/$BIN_NAME"
  if [[ ! -f "$ARM_BIN" || ! -f "$X86_BIN" ]]; then
    echo "ERROR: Universal slice binary missing ($ARM_BIN / $X86_BIN)" >&2
    exit 1
  fi
else
  echo "==> Building $APP_NAME $VERSION (release)..."
  swift build -c release
  BIN_PATH="$PROJECT_DIR/.build/release/$BIN_NAME"
  if [[ ! -f "$BIN_PATH" ]]; then
    echo "ERROR: Binary not found at $BIN_PATH" >&2
    exit 1
  fi
fi

echo "==> Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"

if [[ "$UNIVERSAL" -eq 1 ]]; then
  lipo -create "$ARM_BIN" "$X86_BIN" -output "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
else
  cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
fi
rm -rf "$APP_BUNDLE/Contents/Resources/Pets" "$APP_BUNDLE/Contents/Resources/Sprites" "$APP_BUNDLE/Contents/Resources/Clips" "$APP_BUNDLE/Contents/Resources/Sounds"
cp -R "$PROJECT_DIR/Sources/PawMate/Resources/Pets" "$APP_BUNDLE/Contents/Resources/Pets"

# Generate clean species-neutral PawMate rounded-card AppIcon.icns
ICONSET_DIR="$BUILD_DIR/AppIcon.iconset"
rm -rf "$ICONSET_DIR"
mkdir -p "$ICONSET_DIR"

swift - "$BUILD_DIR/AppIcon1024.png" <<'SWIFT'
import AppKit

let dst = CommandLine.arguments[1]
let size: CGFloat = 1024
let img = NSImage(size: NSSize(width: size, height: size))
img.lockFocus()

let rect = NSRect(x: 80, y: 80, width: size - 160, height: size - 160)
let path = NSBezierPath(roundedRect: rect, xRadius: 196, yRadius: 196)
let grad = NSGradient(
    starting: NSColor(calibratedRed: 1.00, green: 0.96, blue: 0.90, alpha: 1.0),
    ending: NSColor(calibratedRed: 0.97, green: 0.87, blue: 0.77, alpha: 1.0)
)
grad?.draw(in: path, angle: -90)

NSColor(calibratedRed: 0.86, green: 0.75, blue: 0.65, alpha: 0.55).setStroke()
path.lineWidth = 8
path.stroke()

// Draw crisp warm-brown pawprint emblem (species-neutral for cats, dogs, and future pets)
let cfg = NSImage.SymbolConfiguration(pointSize: 470, weight: .semibold)
if let paw = NSImage(systemSymbolName: "pawprint.fill", accessibilityDescription: "PawMate")?
    .withSymbolConfiguration(cfg) {
    let tinted = NSImage(size: paw.size)
    tinted.lockFocus()
    NSColor(calibratedRed: 0.36, green: 0.24, blue: 0.18, alpha: 1.0).set()
    let r = NSRect(origin: .zero, size: paw.size)
    paw.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1.0)
    r.fill(using: .sourceIn)
    tinted.unlockFocus()

    let maxDim: CGFloat = 530
    let scale = min(maxDim / max(1, paw.size.width), maxDim / max(1, paw.size.height))
    let tw = paw.size.width * scale
    let th = paw.size.height * scale
    let drawRect = NSRect(
        x: (size - tw) * 0.5,
        y: (size - th) * 0.5 - 8,
        width: tw,
        height: th
    )
    tinted.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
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

GUEST_PLIST_BLOCK=""
if [[ "$GUEST_ONLY" -eq 1 ]]; then
  GUEST_PLIST_BLOCK="    <key>PawMateGuestOnlyMode</key>
    <true/>
    <key>ZhumiGuestOnlyMode</key>
    <true/>"
fi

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
    <string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>$DISPLAY_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>萌爪桌宠需要使用局域网权限，发现同一 Wi-Fi 下小伙伴的电脑，让宠物在彼此桌面之间互相串门。</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_zhumipet._tcp</string>
    </array>
$GUEST_PLIST_BLOCK
</dict>
</plist>
EOF

# Clear Finder metadata and ad-hoc sign so macOS launches smoothly
xattr -cr "$APP_BUNDLE" >/dev/null 2>&1 || true
codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null 2>&1 || true

echo "==> Done! App bundle created at: $APP_BUNDLE"

if [[ "$MAKE_DMG" -eq 1 ]]; then
  ARCH_TAG="arm64"
  if [[ "$UNIVERSAL" -eq 1 ]]; then ARCH_TAG="universal"; fi
  DMG_PATH="$BUILD_DIR/${APP_NAME}-v${VERSION}-macOS-${ARCH_TAG}.dmg"
  STAGING_DIR="$BUILD_DIR/.dmg_staging_${APP_NAME}"
  rm -rf "$STAGING_DIR" "$DMG_PATH"
  mkdir -p "$STAGING_DIR"
  cp -R "$APP_BUNDLE" "$STAGING_DIR/"
  ln -s /Applications "$STAGING_DIR/Applications"
  hdiutil create -volname "$DISPLAY_NAME" -srcfolder "$STAGING_DIR" -ov -format UDZO "$DMG_PATH" >/dev/null
  rm -rf "$STAGING_DIR"
  echo "==> DMG created at: $DMG_PATH"
fi
