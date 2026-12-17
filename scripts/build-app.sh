#!/usr/bin/env bash
# Builds dist/Glide.app (release) and signs it.
# macOS ties Accessibility / Screen Recording grants (and Keychain access) to the app's signature.
# An ad-hoc signature changes with every build, so macOS treats each rebuild as a new app.
# Signing with a stable certificate fixes that. Order of preference:
#   1. $GLIDE_SIGN_IDENTITY (e.g. "Apple Development: you@x")
#   2. "Glide Local Signing" (create it once with ./scripts/make-signing-cert.sh)
#   3. ad-hoc, with the requirement pinned to the bundle id (grants may reset on rebuild)
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release
APP=dist/Glide.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Glide "$APP/Contents/MacOS/Glide"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
IDENTITY="${GLIDE_SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
  if security find-identity -p codesigning 2>/dev/null | grep -q '"Glide Local Signing"'; then
    IDENTITY="Glide Local Signing"
  else
    IDENTITY="-"
    echo "note: ad-hoc signing; permissions may reset on each rebuild. Run ./scripts/make-signing-cert.sh once to fix that."
  fi
fi
if [ "$IDENTITY" = "-" ]; then
  codesign --force --options runtime --entitlements Resources/Glide.entitlements \
    --sign - -r='designated => identifier "com.ashixlab.glide"' "$APP"
else
  codesign --force --options runtime --entitlements Resources/Glide.entitlements --sign "$IDENTITY" "$APP"
fi
echo "Built $APP (signed with: $IDENTITY)"
