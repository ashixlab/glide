#!/usr/bin/env bash
# Renders the scripted README/website demo (no real apps are touched) to docs/media/demo.gif and demo.mp4.
# Needs ffmpeg (brew install ffmpeg).
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release
FRAMES="$(mktemp -d)"; trap 'rm -rf "$FRAMES"' EXIT
.build/release/Glide --demo-frames "$FRAMES"
mkdir -p docs/media
ffmpeg -loglevel error -y -framerate 20 -i "$FRAMES/f%04d.png" \
  -vf "scale=800:-1:flags=lanczos,split[a][b];[a]palettegen=max_colors=160:stats_mode=diff[p];[b][p]paletteuse=dither=bayer:bayer_scale=4:diff_mode=rectangle" \
  -loop 0 docs/media/demo.gif
ffmpeg -loglevel error -y -framerate 20 -i "$FRAMES/f%04d.png" -c:v libx264 -pix_fmt yuv420p -crf 22 -movflags +faststart docs/media/demo.mp4
ls -lh docs/media/demo.gif docs/media/demo.mp4
