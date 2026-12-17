#!/usr/bin/env bash
# Builds dist/Glide.dmg (app + a shortcut to Applications) for a GitHub release.
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/build-app.sh
STAGE="$(mktemp -d)"; trap 'rm -rf "$STAGE"' EXIT
cp -R dist/Glide.app "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f dist/Glide.dmg
hdiutil create -quiet -volname "Glide" -srcfolder "$STAGE" -fs HFS+ -format UDZO -imagekey zlib-level=9 dist/Glide.dmg
shasum -a 256 dist/Glide.dmg | tee dist/Glide.dmg.sha256
ls -lh dist/Glide.dmg
