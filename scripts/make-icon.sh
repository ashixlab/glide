#!/usr/bin/env bash
# Renders the app icon to Resources/AppIcon.icns and docs/media/logo.png.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
.build/release/Glide --render-icon "$T/icon.png"
mkdir -p "$T/AppIcon.iconset" docs/media
for s in 16 32 128 256 512; do
  sips -z $s $s "$T/icon.png" --out "$T/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$T/icon.png" --out "$T/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$T/AppIcon.iconset" -o Resources/AppIcon.icns
sips -z 256 256 "$T/icon.png" --out docs/media/logo.png >/dev/null
cp "$T/icon.png" docs/media/icon-1024.png
echo "wrote Resources/AppIcon.icns, docs/media/logo.png"
