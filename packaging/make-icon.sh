#!/bin/bash
# Generate build-assets/AppIcon.icns from the Swift icon renderer.
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR="build-assets"
ICONSET="$OUT_DIR/AppIcon.iconset"
PNG="$OUT_DIR/icon-1024.png"
mkdir -p "$ICONSET"

echo "→ Rendering base icon…"
swift packaging/icongen.swift "$PNG"

echo "→ Building iconset…"
sips -z 16 16     "$PNG" --out "$ICONSET/icon_16x16.png"      >/dev/null
sips -z 32 32     "$PNG" --out "$ICONSET/icon_16x16@2x.png"   >/dev/null
sips -z 32 32     "$PNG" --out "$ICONSET/icon_32x32.png"      >/dev/null
sips -z 64 64     "$PNG" --out "$ICONSET/icon_32x32@2x.png"   >/dev/null
sips -z 128 128   "$PNG" --out "$ICONSET/icon_128x128.png"    >/dev/null
sips -z 256 256   "$PNG" --out "$ICONSET/icon_128x128@2x.png" >/dev/null
sips -z 256 256   "$PNG" --out "$ICONSET/icon_256x256.png"    >/dev/null
sips -z 512 512   "$PNG" --out "$ICONSET/icon_256x256@2x.png" >/dev/null
sips -z 512 512   "$PNG" --out "$ICONSET/icon_512x512.png"    >/dev/null
cp "$PNG"                "$ICONSET/icon_512x512@2x.png"

iconutil -c icns "$ICONSET" -o "$OUT_DIR/AppIcon.icns"
echo "✓ $OUT_DIR/AppIcon.icns"
