# Use Speedy as a library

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

This example needs an FFmpeg with the `ocio` filter, which most packaged builds
lack: see [HDR output](../README.md#hdr-output). Without the two color lines,
FFmpeg 4.3 or later with the `libx264` encoder is enough, which most builds have.
`ffmpeg` and `ffprobe` must both be on `PATH`.

The library always defaults to Rec.709, so ask for HDR explicitly. Use
`VideoProcessor::new_multi` to stitch clips.

`process` shows a progress bar if standard error is a terminal. To keep your log
lines out of it, have your logger print inside `beside_progress_bar`. For a
progress display of your own, `FFmpegCommand::execute` takes a callback, which
gets how much of the output is written, in percent.
