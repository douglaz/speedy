# Speedy

Turn raw camera and drone footage into finished video with one command. Speedy
is a Rust command-line tool, built on FFmpeg, for speed changes, clip stitching,
color grading, HDR delivery and stabilization.

- **Your originals are safe.** Speedy refuses an output path that is also an
  input, whether named directly, reached through a link, or picked up from an
  input directory.
- **No half-written results.** The output appears, or replaces an existing file,
  only once it is complete. A failed or interrupted run leaves it as it was.
- **Mistakes surface early.** Unsupported option combinations stop with an error
  before any encoding starts.
- **Speed-ups stay small.** A 10× speed-up of 30 fps footage stays at 30 fps
  instead of becoming a 300 fps file.
- **One static binary on Linux.** It needs only `ffmpeg` and `ffprobe` on `PATH`.

## Quick start

Install FFmpeg 4.3 or later: `sudo apt install ffmpeg`, `brew install ffmpeg-full`,
or [ffmpeg.org](https://ffmpeg.org/download.html). Homebrew does not put
`ffmpeg-full` on `PATH`; add the `bin` folder in `brew --prefix ffmpeg-full`. Its
plain `ffmpeg` works too, but without `--stabilize`. Then build Speedy with Rust
1.88 or later:

```bash
git clone https://github.com/douglaz/speedy.git
cd speedy
cargo build --release          # target/release/speedy
```

Or build the static Linux binary with Nix:

```bash
nix build                      # result/bin/speedy
nix run . -- -i input.mp4 -o output.mp4 --speed 2.0
```

Published versions are on the
[releases page](https://github.com/douglaz/speedy/releases). When a release has
a `SHA256SUMS` file, check your download with
`sha256sum --check --ignore-missing SHA256SUMS`.

## Examples

```bash
# Double the speed; audio pitch is corrected
speedy -i input.mp4 -o output.mp4 --speed 2.0

# Apply your own LUT
speedy -i input.mp4 -o output.mp4 --lut color_grade.cube

# Grade DJI Mavic 4 Pro D-Log footage with a preset
speedy -i drone.mp4 -o graded.mp4 --preset mavic4pro-dlog

# Stitch clips in the given order, or a whole folder sorted by filename
speedy -i clip1.mp4 clip2.mp4 clip3.mp4 -o combined.mp4
speedy -i /path/to/clips -o combined.mp4

# D-Log folder to a stabilized, dehazed 10× Rec.709 hyperlapse
speedy -i /path/to/clips -o hyperlapse.mp4 --input-color dji-dlog \
  --output-color rec709 --speed 10 --dehaze 0.2 --stabilize

# Denoise, sharpen, downscale and encode as H.265
speedy -i input.mp4 -o clean.mp4 --denoise 4 --sharpen 0.6 \
  --scale 1920:-2 --codec h265 --quality 18
```

## Key capabilities

| Area | Options |
| --- | --- |
| Speed | `--speed`, `--output-fps` (default: source frame rate) |
| Source color | `--input-color` or `--profile`: `standard`, `dji-dlog`, `dji-dlog-m`, `s-log`, `c-log`, `v-log`, `f-log` |
| Output color | `--output-color rec709` or `hlg` |
| Grading | `--lut`, `--contrast`, `--saturation`, `--dehaze`; HDR only: `--exposure`, `--lut-space` |
| Rec.709 only | `--vibrance`, `--curves`, `--color-balance`, `--selective-color`, `--hue-shift`, `--denoise`, `--sharpen` |
| Stabilization | `--stabilize`, `--stabilize-smoothing`, `--no-stabilize` (Rec.709 only) |
| Encoding | `--codec` (`h264`, `h265`, `vp9`, `av1`, `prores`), `--quality` (CRF) or `--bitrate`, `--threads` |
| Picture | `--scale`, `--no-auto-rotate` |
| Decoding | `--hw-accel` (VAAPI on Linux, VideoToolbox on macOS, DXVA2 on Windows) |

`speedy --help` is the full reference, with ranges and defaults.

### Good to know

- Stitching keeps sound in sync with the picture in one 48 kHz stereo track.
  Clips without sound, or with sound that cannot be decoded from its start, are
  silent. There is no audio track if no clip has a usable one, or if encoding
  with sound fails. FFmpeg 8.1 and later fail if most of a track is damaged;
  older versions leave only the damaged part silent.
- At half speed and slower, the sound is early: by up to about 0.1 s down to
  quarter speed, and more below that.
- Stabilized output keeps its sound, from the first picture on. If the sound
  cannot be used, or the output format cannot hold it, the video is silent, with
  a warning.
- The output has to be a regular file: links, devices and playlists (`.m3u8`,
  `.mpd`) are refused. The video is first written inside a private
  `.speedy-tmp-*` directory next to it. A killed run leaves that behind, and you
  can delete it; so does a run that cannot move the finished video out of it,
  and says where the video is.
- `--bitrate` replaces the constant quality of the preset or the default. ProRes
  takes neither flag.
- Clips of different size or orientation are scaled and padded to one frame.
- When stitching, each clip is stabilized on its own, so the smoothing never
  crosses a cut.
- Stabilization works in 8 bits. For 10-bit H.265 from a preset that stabilizes
  (`mavic4pro-dlog`, `dji`, `gopro`), add `--no-stabilize`.

### Presets

| Use | Presets |
| --- | --- |
| Cameras | `mavic4pro-dlog`, `dji`, `gopro`, `sony-slog`, `canon-clog` |
| Platforms | `instagram`, `youtube`, `tiktok` |
| Export | `cinema4k` (ProRes), `archive`, `preview` |
| Looks | `natural`, `cinematic`, `portrait` |

Flags you pass override the preset. Presets always produce Rec.709.
`speedy --list-presets` describes each one.

`mavic4pro-dlog`, `dji` and `gopro` stabilize, and their output has the
recorded sound, such as wind or voices. Speedy has no option for a silent file;
`ffmpeg -i out.mp4 -c copy -an silent.mp4` makes one.

### Log footage and LUTs

DJI's official Rec.709 LUTs for D-Log (Mavic 4 Pro) and D-Log M are built into
the binary and applied automatically on the Rec.709 route. For other log
profiles, put the LUT in `luts/` under the working directory:

- `sony_slog_to_rec709.cube`
- `canon_clog_to_rec709.cube`
- `panasonic_vlog_to_rec709.cube`
- `fujifilm_flog_to_rec709.cube`

If that file is missing, Speedy warns and skips the conversion; your other
adjustments still run.

## HDR output

**DJI D-Log input is delivered as HDR by default**: Rec.2100 HLG in 10-bit HEVC,
ready for a YouTube HDR upload, graded through ACES. Pass `--output-color rec709`
for a standard-range file instead.

HDR needs an FFmpeg 8 build with OpenColorIO 2.5 (the `ocio` filter) and
`zscale`. Most packaged builds lack `ocio`, but this repository's Nix shell
includes it:

```bash
nix build
nix develop -c ./result/bin/speedy -i DJI_0001.MP4 -o hdr.mp4 \
  --input-color dji-dlog --exposure 1.0 --contrast 1.1
```

- `--exposure` is in stops and defaults to `0.7`; your value replaces it.
- A LUT must work in ACEScct and be declared with `--lut-space acescct`.
- Only H.265 through `libx265` is supported, at CRF 18 unless you set `--quality`
  or `--bitrate`.
- D-Log M and the other log profiles, presets, stabilization and the
  Rec.709-only options are refused with an error.

## Use it as a library

```toml
[dependencies]
speedy-core = { git = "https://github.com/douglaz/speedy.git" }
```

```rust
use speedy_core::{InputColor, OutputColor, VideoProcessor};

VideoProcessor::new("dlog.mp4", "hdr.mp4")
    .input_color(InputColor::DjiDLogDGamut)
    .output_color(OutputColor::Rec2100Hlg)
    .process()?;
```

The library always defaults to Rec.709, so ask for HDR explicitly. Use
`VideoProcessor::new_multi` to stitch clips.

## Development

`nix develop` provides Rust, FFmpeg with OpenColorIO, and the Git hooks that
check formatting and clippy.

```bash
nix develop -c cargo fmt --check
nix develop -c cargo clippy --workspace -- -D warnings
nix develop -c cargo test --workspace
```

| Where | What |
| --- | --- |
| [`speedy-core/`](speedy-core/src/lib.rs) | Library: FFmpeg commands, color pipeline, stabilization, presets |
| [`speedy-cli/`](speedy-cli/src/main.rs) | The `speedy` command |
| [`luts/`](luts) | DJI's Rec.709 conversion LUTs |
| [`CONVENTIONS.md`](CONVENTIONS.md) | Coding conventions |

Issues and pull requests are welcome.

## License

MIT or Apache-2.0, at your option.
