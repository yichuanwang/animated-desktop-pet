#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
VERSION="${1:-1.6.0}"
TAG="v${VERSION#v}"
CLEAN_VERSION="${VERSION#v}"

RELEASE_DIR="$PROJECT_DIR/Build/Release"
APP_BUNDLE="$PROJECT_DIR/Build/PawMate.app"
GUEST_BUNDLE="$PROJECT_DIR/Build/PawMateGuest.app"
STAGE_DIR="$RELEASE_DIR/dmg-staging"
DMG_NAME="PawMate-${TAG}-macOS-universal.dmg"
ZIP_NAME="PawMate-${TAG}-macOS-universal.zip"
GUEST_DMG_NAME="PawMateGuest-${TAG}-macOS-universal.dmg"
GUEST_ZIP_NAME="PawMateGuest-${TAG}-macOS-universal.zip"
DMG_PATH="$RELEASE_DIR/$DMG_NAME"
ZIP_PATH="$RELEASE_DIR/$ZIP_NAME"
GUEST_DMG_PATH="$RELEASE_DIR/$GUEST_DMG_NAME"
GUEST_ZIP_PATH="$RELEASE_DIR/$GUEST_ZIP_NAME"

"$SCRIPT_DIR/build_app.sh" --universal --version "$CLEAN_VERSION"
"$SCRIPT_DIR/build_app.sh" --universal --guest-only --version "$CLEAN_VERSION"

echo "==> Verifying universal binary and signature..."
lipo -info "$APP_BUNDLE/Contents/MacOS/PawMate"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "==> Auditing binary for SwiftPM Bundle.module / hardcoded build paths..."
if strings "$APP_BUNDLE/Contents/MacOS/PawMate" | grep -E "PawMate_PawMate\.bundle|ZhumiPet_ZhumiPet\.bundle|could not load resource bundle|$PROJECT_DIR" >/dev/null; then
  echo "ERROR: Release binary still contains SwiftPM resource bundle or hardcoded build-machine paths!" >&2
  strings "$APP_BUNDLE/Contents/MacOS/PawMate" | grep -E "PawMate_PawMate\.bundle|ZhumiPet_ZhumiPet\.bundle|could not load resource bundle|$PROJECT_DIR" | head -n 10 >&2
  exit 1
fi

echo "==> Running isolated standalone smoke test (clean HOME & /tmp working dir)..."
SMOKE_DIR="$(mktemp -d /tmp/pawmate-smoke.XXXXXX)"
SMOKE_HOME="$SMOKE_DIR/home"
mkdir -p "$SMOKE_HOME"
cp -R "$APP_BUNDLE" "$SMOKE_DIR/PawMate.app"
SMOKE_LOG="$SMOKE_DIR/smoke.log"
(
  cd /tmp
  HOME="$SMOKE_HOME" "$SMOKE_DIR/PawMate.app/Contents/MacOS/PawMate" >"$SMOKE_LOG" 2>&1 &
  SMOKE_PID=$!
  sleep 2
  if ! kill -0 "$SMOKE_PID" 2>/dev/null; then
    echo "ERROR: Standalone PawMate.app exited/crashed prematurely during smoke test!" >&2
    cat "$SMOKE_LOG" >&2
    exit 1
  fi
  kill "$SMOKE_PID" 2>/dev/null || true
  wait "$SMOKE_PID" 2>/dev/null || true
)
if ! grep -q "PetPackStore discovered" "$SMOKE_LOG" || ! grep -q "ClipStore discovered" "$SMOKE_LOG"; then
  echo "ERROR: Standalone smoke test did not confirm PetPackStore/ClipStore startup!" >&2
  cat "$SMOKE_LOG" >&2
  rm -rf "$SMOKE_DIR"
  exit 1
fi
echo "    Smoke test passed:"
grep -E "PetPackStore|ClipStore" "$SMOKE_LOG" | sed 's/^/    /'
rm -rf "$SMOKE_DIR"

rm -rf "$RELEASE_DIR"
mkdir -p "$STAGE_DIR"

echo "==> Creating $ZIP_NAME..."
ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"

echo "==> Creating $DMG_NAME..."
cp -R "$APP_BUNDLE" "$STAGE_DIR/PawMate.app"
ln -s /Applications "$STAGE_DIR/Applications"
hdiutil create \
  -volname "PawMate ${TAG}" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DMG_PATH" >/dev/null
rm -rf "$STAGE_DIR"

echo "==> Creating $GUEST_ZIP_NAME..."
ditto -c -k --sequesterRsrc --keepParent "$GUEST_BUNDLE" "$GUEST_ZIP_PATH"

echo "==> Creating $GUEST_DMG_NAME..."
mkdir -p "$STAGE_DIR"
cp -R "$GUEST_BUNDLE" "$STAGE_DIR/PawMateGuest.app"
ln -s /Applications "$STAGE_DIR/Applications"
hdiutil create \
  -volname "PawMateGuest ${TAG}" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$GUEST_DMG_PATH" >/dev/null
rm -rf "$STAGE_DIR"

echo "==> Generating SHA256SUMS.txt..."
(cd "$RELEASE_DIR" && shasum -a 256 "$DMG_NAME" "$ZIP_NAME" "$GUEST_DMG_NAME" "$GUEST_ZIP_NAME" > SHA256SUMS.txt)

echo "==> Release artifacts ready:"
ls -lh "$RELEASE_DIR"
cat "$RELEASE_DIR/SHA256SUMS.txt"
