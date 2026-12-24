#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
VERSION="${1:-1.2.0}"
TAG="v${VERSION#v}"
CLEAN_VERSION="${VERSION#v}"

RELEASE_DIR="$PROJECT_DIR/Build/Release"
APP_BUNDLE="$PROJECT_DIR/Build/ZhumiPet.app"
STAGE_DIR="$RELEASE_DIR/dmg-staging"
DMG_NAME="ZhumiPet-${TAG}-macOS-universal.dmg"
ZIP_NAME="ZhumiPet-${TAG}-macOS-universal.zip"
DMG_PATH="$RELEASE_DIR/$DMG_NAME"
ZIP_PATH="$RELEASE_DIR/$ZIP_NAME"

"$SCRIPT_DIR/build_app.sh" --universal --version "$CLEAN_VERSION"

echo "==> Verifying universal binary and signature..."
lipo -info "$APP_BUNDLE/Contents/MacOS/ZhumiPet"
codesign --verify --deep --strict "$APP_BUNDLE"

rm -rf "$RELEASE_DIR"
mkdir -p "$STAGE_DIR"

echo "==> Creating $ZIP_NAME..."
ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"

echo "==> Creating $DMG_NAME..."
cp -R "$APP_BUNDLE" "$STAGE_DIR/ZhumiPet.app"
ln -s /Applications "$STAGE_DIR/Applications"
hdiutil create \
  -volname "ZhumiPet ${TAG}" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DMG_PATH" >/dev/null
rm -rf "$STAGE_DIR"

echo "==> Generating SHA256SUMS.txt..."
(cd "$RELEASE_DIR" && shasum -a 256 "$DMG_NAME" "$ZIP_NAME" > SHA256SUMS.txt)

echo "==> Release artifacts ready:"
ls -lh "$RELEASE_DIR"
cat "$RELEASE_DIR/SHA256SUMS.txt"
