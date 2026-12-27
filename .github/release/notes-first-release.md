
## First release

Speedy turns raw camera and drone footage into finished video with one command:
speed changes, clip stitching, color grading, HDR delivery and stabilization.

- Stitched videos keep the sound of their clips, in sync with the picture.
- Stabilized videos keep their sound too. That includes the presets that
  stabilize, `mavic4pro-dlog`, `dji` and `gopro`: their output has the recorded
  sound, such as wind or voices.

Known limits:

- DJI D-Log input is delivered as HDR by default. That needs an FFmpeg 8 build
  with OpenColorIO, which most packaged builds lack. `--output-color rec709`
  makes a standard-range file with any supported FFmpeg.
- At half speed and slower, the sound is early, often by a tenth of a second or
  more.
- Stabilization needs an FFmpeg with libvidstab, and works in 8 bits and Rec.709
  only.
- There is no option for a video without sound.
