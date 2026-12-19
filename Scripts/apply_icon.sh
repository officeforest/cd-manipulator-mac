#!/usr/bin/env bash
set -euo pipefail
shopt -s nullglob

ICON_PATH="Assets/AppIcon.icns"
if [ ! -f "$ICON_PATH" ]; then
    swift Scripts/generate_icon.swift "$ICON_PATH"
fi

for APP_DIR in dist/*.app *.app; do
    [ -d "$APP_DIR" ] || continue
    mkdir -p "$APP_DIR/Contents/Resources"
    cp "$ICON_PATH" "$APP_DIR/Contents/Resources/AppIcon.icns"

    PLIST="$APP_DIR/Contents/Info.plist"
    if [ -f "$PLIST" ]; then
        /usr/libexec/PlistBuddy -c "Set :CFBundleIconFile AppIcon" "$PLIST" 2>/dev/null || \
        /usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" "$PLIST"
        /usr/libexec/PlistBuddy -c "Set :CFBundleIconName AppIcon" "$PLIST" 2>/dev/null || \
        /usr/libexec/PlistBuddy -c "Add :CFBundleIconName string AppIcon" "$PLIST"
    fi

    codesign --force --deep --sign - "$APP_DIR" >/dev/null 2>&1 || true
    touch "$APP_DIR"
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_DIR" >/dev/null 2>&1 || true
    echo "Applied AppIcon.icns to $APP_DIR"
done
