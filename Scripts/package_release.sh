#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
VERSION="${1:-1.6.2}"
TAG="v${VERSION#v}"
CLEAN_VERSION="${VERSION#v}"
REPO="${PAWMATE_GITHUB_REPO:-yichuanwang/animated-desktop-pet}"

RELEASE_DIR="$PROJECT_DIR/Build/Release"
APP_BUNDLE="$PROJECT_DIR/Build/PawMate.app"
GUEST_BUNDLE="$PROJECT_DIR/Build/PawMateGuest.app"
STAGE_DIR="$RELEASE_DIR/dmg-staging"
DMG_NAME="PawMate-${TAG}-macOS-universal.dmg"
ZIP_NAME="PawMate-${TAG}-macOS-universal.zip"
GUEST_DMG_NAME="PawMateGuest-${TAG}-macOS-universal.dmg"
GUEST_ZIP_NAME="PawMateGuest-${TAG}-macOS-universal.zip"
CORE_ZIP_NAME="delta-core-PawMate-${TAG}-macOS-universal.zip"
GUEST_CORE_ZIP_NAME="delta-core-PawMateGuest-${TAG}-macOS-universal.zip"
DELTA_MANIFEST_NAME="delta-manifest-${TAG}.json"
DMG_PATH="$RELEASE_DIR/$DMG_NAME"
ZIP_PATH="$RELEASE_DIR/$ZIP_NAME"
GUEST_DMG_PATH="$RELEASE_DIR/$GUEST_DMG_NAME"
GUEST_ZIP_PATH="$RELEASE_DIR/$GUEST_ZIP_NAME"
CORE_ZIP_PATH="$RELEASE_DIR/$CORE_ZIP_NAME"
GUEST_CORE_ZIP_PATH="$RELEASE_DIR/$GUEST_CORE_ZIP_NAME"
DELTA_MANIFEST_PATH="$RELEASE_DIR/$DELTA_MANIFEST_NAME"

"$SCRIPT_DIR/build_app.sh" --universal --version "$CLEAN_VERSION"
"$SCRIPT_DIR/build_app.sh" --universal --guest-only --version "$CLEAN_VERSION"

echo "==> Verifying universal binary and signature..."
lipo -info "$APP_BUNDLE/Contents/MacOS/PawMate"
codesign --verify --deep --strict "$APP_BUNDLE"
codesign --verify --deep --strict "$GUEST_BUNDLE"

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

echo "==> Creating lightweight delta core archives (~2 MB each)..."
CORE_STAGE="$RELEASE_DIR/core-staging"
rm -rf "$CORE_STAGE"
mkdir -p "$CORE_STAGE"
cp -R "$APP_BUNDLE" "$CORE_STAGE/PawMate.app"
rm -rf "$CORE_STAGE/PawMate.app/Contents/Resources/Pets"
ditto -c -k --sequesterRsrc --keepParent "$CORE_STAGE/PawMate.app" "$CORE_ZIP_PATH"

cp -R "$GUEST_BUNDLE" "$CORE_STAGE/PawMateGuest.app"
rm -rf "$CORE_STAGE/PawMateGuest.app/Contents/Resources/Pets"
ditto -c -k --sequesterRsrc --keepParent "$CORE_STAGE/PawMateGuest.app" "$GUEST_CORE_ZIP_PATH"
rm -rf "$CORE_STAGE"

echo "==> Generating $DELTA_MANIFEST_NAME..."
python3 - "$APP_BUNDLE/Contents/Resources" "$CORE_ZIP_PATH" "$GUEST_CORE_ZIP_PATH" "$DELTA_MANIFEST_PATH" "$CLEAN_VERSION" "$TAG" "$REPO" "$CORE_ZIP_NAME" "$GUEST_CORE_ZIP_NAME" <<'PY'
import hashlib, json, os, sys

res_root, core_zip, guest_core_zip, out_path, version, tag, repo, core_name, guest_core_name = sys.argv[1:10]
pets_root = os.path.join(res_root, "Pets")

def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()

entries = []
for dirpath, dirnames, filenames in os.walk(pets_root):
    dirnames.sort()
    filenames.sort()
    for fn in filenames:
        if fn == ".DS_Store":
            continue
        full = os.path.join(dirpath, fn)
        rel = os.path.relpath(full, res_root).replace(os.sep, "/")
        entries.append({
            "path": rel,
            "size": os.path.getsize(full),
            "sha256": sha256_file(full),
        })

manifest = {
    "schemaVersion": 1,
    "version": version,
    "tag": tag,
    "repo": repo,
    "coreAsset": core_name,
    "coreSize": os.path.getsize(core_zip),
    "coreSha256": sha256_file(core_zip),
    "guestCoreAsset": guest_core_name,
    "guestCoreSize": os.path.getsize(guest_core_zip),
    "guestCoreSha256": sha256_file(guest_core_zip),
    "resourcePrefixInRepo": "Sources/PawMate/Resources/",
    "files": entries,
}

with open(out_path, "w", encoding="utf-8") as f:
    json.dump(manifest, f, indent=2, ensure_ascii=False)
    f.write("\n")

print(f"    Indexed {len(entries)} resource files ({sum(e['size'] for e in entries) / (1024*1024):.1f} MB total); core={manifest['coreSize'] / (1024*1024):.2f} MB")
PY

echo "==> Verifying delta reassembly + codesign integrity..."
DELTA_VERIFY="$(mktemp -d /tmp/pawmate-delta-verify.XXXXXX)"
ditto -x -k "$CORE_ZIP_PATH" "$DELTA_VERIFY"
cp -R "$APP_BUNDLE/Contents/Resources/Pets" "$DELTA_VERIFY/PawMate.app/Contents/Resources/Pets"
codesign --verify --deep --strict "$DELTA_VERIFY/PawMate.app"
rm -rf "$DELTA_VERIFY"
echo "    Delta reassembly codesign check PASSED!"

echo "==> Generating SHA256SUMS.txt..."
(cd "$RELEASE_DIR" && shasum -a 256 \
  "$DMG_NAME" \
  "$ZIP_NAME" \
  "$GUEST_DMG_NAME" \
  "$GUEST_ZIP_NAME" \
  "$CORE_ZIP_NAME" \
  "$GUEST_CORE_ZIP_NAME" \
  "$DELTA_MANIFEST_NAME" \
  > SHA256SUMS.txt)

echo "==> Release artifacts ready:"
ls -lh "$RELEASE_DIR"
cat "$RELEASE_DIR/SHA256SUMS.txt"
