#!/usr/bin/env bash
set -euo pipefail

APP_NAME="CDManipulatorKai"
APP_BUNDLE="dist/${APP_NAME}.app"
VERSION="${VERSION:-1.0.0}"
ARCH="$(uname -m)"
DMG_NAME="${APP_NAME}-v${VERSION}-macos-${ARCH}.dmg"
DMG_PATH="dist/${DMG_NAME}"
VOL_NAME="CD Manipulator Kai"

if [ ! -d "$APP_BUNDLE" ]; then
    echo "App bundle not found. Building app first..."
    make app
fi

if [ -f "Scripts/apply_icon.sh" ]; then
    bash Scripts/apply_icon.sh
fi

STAGING_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cdmkai_dmg.XXXXXX")"
cleanup() {
    rm -rf "$STAGING_DIR"
}
trap cleanup EXIT

echo "Staging files for DMG..."
cp -R "$APP_BUNDLE" "$STAGING_DIR/"
ln -s /Applications "$STAGING_DIR/Applications"

if [ -f "README.md" ]; then
    cp "README.md" "$STAGING_DIR/README.md"
fi

if [ -f "Assets/AppIcon.icns" ]; then
    cp "Assets/AppIcon.icns" "$STAGING_DIR/.VolumeIcon.icns"
    if command -v SetFile >/dev/null 2>&1; then
        SetFile -a C "$STAGING_DIR" || true
    fi
fi

rm -f "$DMG_PATH" "${DMG_PATH}.sha256"

echo "Creating compressed DMG: $DMG_PATH ..."
hdiutil create \
    -volname "$VOL_NAME" \
    -srcfolder "$STAGING_DIR" \
    -ov \
    -format UDZO \
    -imagekey zlib-level=9 \
    "$DMG_PATH"

(
    cd dist
    shasum -a 256 "$DMG_NAME" > "${DMG_NAME}.sha256"
)

echo "=========================================="
echo "DMG packaged : $DMG_PATH"
echo "SHA-256      : $(cat "${DMG_PATH}.sha256")"
echo "=========================================="
