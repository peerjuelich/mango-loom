#!/bin/bash
# Build Mango Loom and assemble a signed .app bundle.
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="Mango Loom"
EXECUTABLE="MangoLoom"
BUNDLE_ID="com.mangoloom.recorder"
# shellcheck disable=SC1091
source ./version.env
# Optional private settings for your own builds (gitignored), e.g.
#   MANGO_DIAG_URL="https://…"        enables "Send log" in Diagnostics
#   MANGO_SIGN_IDENTITY="<SHA-1>"     codesign with this identity ("-" = ad-hoc)
if [ -f ./local.env ]; then
    # shellcheck disable=SC1091
    source ./local.env
fi
MANGO_DIAG_URL="${MANGO_DIAG_URL:-}"
MANGO_SIGN_IDENTITY="${MANGO_SIGN_IDENTITY:-}"
VERSION="${MARKETING_VERSION}"
BUILD="${BUILD_NUMBER}"
OUT_DIR="build"
APP="${OUT_DIR}/${APP_NAME}.app"

echo "→ Compiling (release)…"
swift build -c release
BIN="$(swift build -c release --show-bin-path)/${EXECUTABLE}"

echo "→ Assembling ${APP}…"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/${EXECUTABLE}"

# App icon (generate once if missing).
if [ ! -f build-assets/AppIcon.icns ]; then
    ./packaging/make-icon.sh
fi
cp build-assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>            <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>     <string>${APP_NAME}</string>
    <key>CFBundleExecutable</key>      <string>${EXECUTABLE}</string>
    <key>CFBundleIdentifier</key>      <string>${BUNDLE_ID}</string>
    <key>CFBundlePackageType</key>     <string>APPL</string>
    <key>CFBundleShortVersionString</key> <string>${VERSION}</string>
    <key>CFBundleVersion</key>         <string>${BUILD}</string>
    <key>LSMinimumSystemVersion</key>  <string>15.0</string>
    <key>CFBundleIconFile</key>        <string>AppIcon</string>
    <key>CFBundleIconName</key>        <string>AppIcon</string>
    <key>NSHighResolutionCapable</key> <true/>
    <key>NSPrincipalClass</key>        <string>NSApplication</string>
    <key>LSApplicationCategoryType</key> <string>public.app-category.productivity</string>
    <key>NSCameraUsageDescription</key>
    <string>Mango Loom shows your camera in the recording bubble.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>Mango Loom records your microphone narration.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>Mango Loom transcribes your recordings on-device, locally on your Mac.</string>
</dict>
</plist>
PLIST
if [ -n "$MANGO_DIAG_URL" ]; then
    plutil -insert MLDiagnosticsUploadURL -string "$MANGO_DIAG_URL" "$APP/Contents/Info.plist"
fi

# Signing strategy:
#  • "Developer ID Application" → hardened runtime + secure timestamp + entitlements,
#    so the app can be notarized and opens cleanly on any Mac (no Gatekeeper block).
#  • else "Apple Development" → local-only signing (keeps TCC permissions stable across rebuilds).
#  • else ad-hoc.
DEVID_ID=""
APPLEDEV_ID=""
if [ -z "$MANGO_SIGN_IDENTITY" ]; then
    # A clean machine may have no matching identities. Empty matches are normal.
    identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    DEVID_ID="$(awk '/Developer ID Application/ && !/CSSMERR/ {print $2; exit}' <<< "$identities")"
    APPLEDEV_ID="$(awk '/Apple Development/ && !/CSSMERR/ {print $2; exit}' <<< "$identities")"
fi
if [ "$MANGO_SIGN_IDENTITY" = "-" ]; then
    echo "→ Code signing (ad-hoc, requested by MANGO_SIGN_IDENTITY)…"
    codesign --force --sign - --identifier "${BUNDLE_ID}" --timestamp=none "$APP"
elif [ -n "$MANGO_SIGN_IDENTITY" ]; then
    echo "→ Code signing with MANGO_SIGN_IDENTITY…"
    codesign --force --options runtime --timestamp \
        --entitlements packaging/MangoLoom.entitlements \
        --sign "$MANGO_SIGN_IDENTITY" --identifier "${BUNDLE_ID}" "$APP"
elif [ -n "$DEVID_ID" ]; then
    echo "→ Code signing with Developer ID ${DEVID_ID} (hardened runtime, for notarization)…"
    codesign --force --options runtime --timestamp \
        --entitlements packaging/MangoLoom.entitlements \
        --sign "$DEVID_ID" --identifier "${BUNDLE_ID}" "$APP"
elif [ -n "$APPLEDEV_ID" ]; then
    echo "→ Code signing with Apple Development ${APPLEDEV_ID} (local only)…"
    codesign --force --sign "$APPLEDEV_ID" --identifier "${BUNDLE_ID}" --timestamp=none "$APP"
else
    echo "→ Code signing (ad-hoc — permissions may re-prompt)…"
    codesign --force --sign - --identifier "${BUNDLE_ID}" --timestamp=none "$APP"
fi

echo "✓ Built ${APP}"
codesign -dv "$APP" 2>&1 | grep -E "Authority|TeamIdentifier|Signature=" | head -3 || true
echo "  Run with:  open \"${APP}\"    (or ./run.sh)"
