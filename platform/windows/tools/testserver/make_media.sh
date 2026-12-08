#!/usr/bin/env bash
# Makes the test picture for server.mjs: media/pattern.h264 (Annex B, baseline, no B-frames,
# one IDR per second) and media/pattern.jpg. Needs ffmpeg. Test pattern only, no real content.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p media
ffmpeg -v error -y -f lavfi -i "testsrc2=size=1280x800:rate=30" -t 4 \
  -c:v libx264 -profile:v baseline -level 4.0 -pix_fmt yuv420p -bf 0 -g 30 -keyint_min 30 -sc_threshold 0 \
  -x264-params "slices=1:repeat-headers=1" -b:v 2500k -f h264 media/pattern.h264
ffmpeg -v error -y -f lavfi -i "testsrc2=size=1280x800:rate=1" -frames:v 1 -q:v 3 media/pattern.jpg
ls -la media
