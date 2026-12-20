#!/bin/bash
# Build Mango Loom and package it into a nicely-designed installable .dmg.
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Mango Loom"
VOL_NAME="Install Mango Loom"
APP="build/${APP_NAME}.app"
DMG="$HOME/Downloads/Mango Loom.dmg"
STAGE="build/dmg-stage"
RW="build/_rw.dmg"
NOTARY_PROFILE="MangoLoom"

# Notarize + staple a .app or .dmg, if Developer ID signing and notarytool
# credentials are set up. Skips cleanly (with a hint) when they aren't.
notarize() {
    local target="$1"
    if ! security find-identity -v -p codesigning | grep -q "Developer ID Application"; then
        echo "  (notarization skipped — no Developer ID certificate)"; return 0
    fi
    if ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
        echo "  (notarization skipped — set up once with: xcrun notarytool store-credentials \"$NOTARY_PROFILE\")"; return 0
    fi
    echo "→ Notarizing $(basename "$target")…"
    if [[ "$target" == *.app ]]; then
        rm -f build/_notarize.zip
        /usr/bin/ditto -c -k --keepParent "$target" build/_notarize.zip
        xcrun notarytool submit build/_notarize.zip --keychain-profile "$NOTARY_PROFILE" --wait
        rm -f build/_notarize.zip
    else
        xcrun notarytool submit "$target" --keychain-profile "$NOTARY_PROFILE" --wait
    fi
    xcrun stapler staple "$target"
}

# 1. Build + sign the app, and (re)generate the window background.
# (The app's code is notarized as part of the DMG submission below — one
#  notarization round instead of two, so releases are much faster.)
./build.sh
swift packaging/bggen.swift build-assets/dmg-bg.png >/dev/null

# 2. Stage contents: app, Applications shortcut, hidden background + volume icon.
echo "→ Staging DMG contents…"
hdiutil detach "/Volumes/${VOL_NAME}" >/dev/null 2>&1 || true
rm -rf "$STAGE" "$DMG" "$RW"
mkdir -p "$STAGE/.background"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
cp build-assets/dmg-bg.png "$STAGE/.background/dmg-bg.png"
cp build-assets/AppIcon.icns "$STAGE/.VolumeIcon.icns"

# 3. Read-write image we can style, with slack for the .DS_Store.
echo "→ Creating disk image…"
hdiutil create -volname "$VOL_NAME" -srcfolder "$STAGE" -fs HFS+ \
    -format UDRW -ov "$RW" >/dev/null
hdiutil attach "$RW" -noverify -noautoopen >/dev/null
VOL="/Volumes/${VOL_NAME}"

# Custom volume icon.
/usr/bin/SetFile -a C "$VOL" 2>/dev/null || true

# 4. Lay out the window (icon view, background, positions).
echo "→ Styling window…"
osascript <<APPLESCRIPT 2>/dev/null || echo "  (window styling skipped — grant Automation access to retry)"
tell application "Finder"
    tell disk "$VOL_NAME"
        open
        delay 0.5
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set the bounds of container window to {200, 140, 860, 588}
        set vo to the icon view options of container window
        set arrangement of vo to not arranged
        set icon size of vo to 128
        set text size of vo to 13
        set background picture of vo to file ".background:dmg-bg.png"
        set position of item "${APP_NAME}.app" of container window to {175, 255}
        set position of item "Applications" of container window to {485, 255}
        update without registering applications
        delay 1
        set the bounds of container window to {200, 140, 860, 588}
        update without registering applications
        delay 1
        close
    end tell
end tell
APPLESCRIPT

sync
hdiutil detach "$VOL" >/dev/null 2>&1 || hdiutil detach "$VOL" -force >/dev/null 2>&1

# 5. Compress to a read-only DMG.
echo "→ Compressing…"
hdiutil convert "$RW" -format UDZO -imagekey zlib-level=9 -o "$DMG" >/dev/null
rm -f "$RW"
rm -rf "$STAGE"

# 6. Notarize + staple the DMG itself so the download opens with no warning.
notarize "$DMG"

echo "✓ Built $DMG"
du -h "$DMG" | awk '{print "  size: " $1}'
