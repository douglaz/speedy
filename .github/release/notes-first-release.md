
## First release

Speedy turns raw camera and drone footage into finished video with one command:
speed changes, clip stitching, color grading, HDR delivery and stabilization.

- Stitched videos keep the sound of their clips, in sync with the picture.
- Stabilized videos keep their sound too. That includes the presets that
  stabilize, `mavic4pro-dlog`, `dji` and `gopro`: their output has the recorded
  sound, such as wind or voices.

Known limits:

- With `--input-color dji-dlog` and no preset, the output is HDR by default. That
  needs an FFmpeg 8 build with OpenColorIO, which most packaged builds lack. Add
  `--output-color rec709` for a standard-range file, which does not need it.
- At half speed and slower, the sound is early, often by a tenth of a second or
  more.
- Stabilization needs an FFmpeg with libvidstab, and works in 8 bits and Rec.709
  only.
- There is no option for a video without sound.
