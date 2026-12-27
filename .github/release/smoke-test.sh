#!/usr/bin/env bash
# Check that an unpacked speedy starts, and joins a red clip with a low tone and a blue clip with a
# high tone into a video that shows and plays the one, then the other.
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
  ffmpeg -nostdin -v error -f lavfi -i "color=$2:size=$3:rate=30:duration=1" \
    -f lavfi -i "sine=frequency=$4:duration=1" -pix_fmt yuv420p "$1"
}
clip one.mp4 red 320x240 300
clip two.mp4 blue 640x360 3000
"$speedy" -i one.mp4 two.mp4 -o joined.mp4

tracks=$(ffprobe -v error -show_entries stream=codec_type -of csv=p=0 joined.mp4 | tr -d '\r' | sort | paste -sd ' ' -)
echo "Tracks: $tracks"
if [ "$tracks" != "audio video" ]; then
  echo "Expected a sound track and a picture" >&2
  exit 1
fi

# The clips last a second each. Count the frames in the clip's colour, and measure its tone alone:
# the filters leave the other clip's tone more than 50 dB weaker.
check() {
  local frames peak tone="bandpass=f=$4:width_type=o:w=0.5"
  frames=$(ffmpeg -nostdin -v error -ss "$2" -t 0.6 -i joined.mp4 -map 0:v -vf scale=1:1:flags=area \
    -pix_fmt rgb24 -f rawvideo - | od -An -v -tu1 | tr -s ' ' '\n' | awk -v colour="$3" '
      NF { value[n++ % 3] = $1 }
      NF && n % 3 == 0 && value[colour] > 100 && value[2 - colour] < 50 { frames++ }
      END { print frames + 0 }')
  peak=$(ffmpeg -nostdin -hide_banner -ss "$2" -t 0.6 -i joined.mp4 -map 0:a \
    -af "$tone,$tone,volumedetect" -f null - 2>&1 | sed -n 's/.*max_volume: -\{0,1\}\([0-9]*\).*/\1/p')
  echo "Clip $1: $frames frames in its colour, its tone ${peak:-not found,} dB below the maximum"
  if [ "$frames" -lt 15 ] || [ "${peak:-99}" -gt 40 ]; then
    echo "The picture or the sound of clip $1 is missing" >&2
    exit 1
  fi
}
check 1 0.2 0 300    # 0: red
check 2 1.2 2 3000   # 2: blue
