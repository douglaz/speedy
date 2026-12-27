#!/usr/bin/env bash
# Check that an unpacked speedy starts, and joins two clips into a video with both pictures and the
# sound of both.
# Needs ffmpeg and ffprobe on PATH.
# Usage: smoke-test.sh SPEEDY VERSION
set -euo pipefail

speedy=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
work=$(mktemp -d)
trap 'cd / && rm -rf -- "$work"' EXIT
cd "$work"

# `tr` removes the carriage returns that Windows programs print.
printed=$("$speedy" --version | tr -d '\r') || { echo "$speedy does not start" >&2; exit 1; }
echo "$printed"
if [ "$printed" != "speedy $2" ]; then
  echo "Expected: speedy $2" >&2
  exit 1
fi

ffmpeg -version | sed -n 1p
clip() {
  ffmpeg -nostdin -v error -f lavfi -i "testsrc2=size=$2:rate=30:duration=1" \
    -f lavfi -i "sine=frequency=$3:duration=1" -pix_fmt yuv420p "$1"
}
clip one.mp4 320x240 440
clip two.mp4 640x360 880
"$speedy" -i one.mp4 two.mp4 -o joined.mp4

tracks=$(ffprobe -v error -show_entries stream=codec_type -of csv=p=0 joined.mp4 | tr -d '\r' | sort | paste -sd ' ' -)
echo "Tracks: $tracks"
if [ "$tracks" != "audio video" ]; then
  echo "Expected a sound track and a picture" >&2
  exit 1
fi

# The clips last a second each.
for second in 0 1; do
  frames=$(ffmpeg -nostdin -v error -ss "$second.2" -t 0.6 -i joined.mp4 -map 0:v -f framemd5 - | grep -vc '^#' || true)
  peak=$(ffmpeg -nostdin -hide_banner -ss "$second.2" -t 0.6 -i joined.mp4 -map 0:a -af volumedetect -f null - 2>&1 |
    sed -n 's/.*max_volume: -\{0,1\}\([0-9]*\).*/\1/p')
  echo "Clip $((second + 1)): $frames frames, loudest sound ${peak:-none} dB below the maximum"
  if [ "$frames" -lt 15 ] || [ "${peak:-99}" -gt 40 ]; then
    echo "The picture or the sound of clip $((second + 1)) is missing" >&2
    exit 1
  fi
done
