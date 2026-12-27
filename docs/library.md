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

The library always defaults to Rec.709, so ask for HDR explicitly. Use
`VideoProcessor::new_multi` to stitch clips.
