//! Two-pass video stabilization using ffmpeg's `vidstab` (`vidstabdetect` +
//! `vidstabtransform`).
//!
//! This is more robust than the single-pass `deshake` filter, and adds two
//! refinements learned from stabilizing stitched drone footage:
//!
//! - **Brightness-normalized detection.** Motion detection runs on a
//!   per-frame-normalized copy (`normalize=smoothing=0`) so a sudden exposure
//!   (EV) change is not misread as camera motion (which otherwise injects a
//!   spurious shake at the moment the exposure shifts).
//! - **Retry + validate.** `vidstabtransform` and some encoders can crash
//!   intermittently (e.g. an NVENC session teardown segfault) and leave a
//!   truncated, moov-less file. Each pass is retried until its output validates
//!   (the transform's frame count must match the input), rather than trusting a
//!   single exit code. An error that FFmpeg reports itself is final.
//!
//! Per-segment stabilization (stabilizing each clip independently before
//! concatenation) lives in [`crate::video_processor`]; it relies on these
//! primitives so that smoothing never crosses a hard cut between clips.

use anyhow::{Context, Result, anyhow, bail, ensure};
use std::path::{Path, PathBuf};
use std::process::Stdio;

use crate::color::{filter_listing, listed};
use crate::ffmpeg_wrapper::{
    Length, PROGRESS, absolutize, count_packets, ensure_not_interrupted, follow, hevc_tag,
    is_mp4_family, map_film, may_recover, metadata_of, probe, tool,
};
use crate::{FFmpegCommand, RateControl};

/// Tunables for the two `vidstab` passes.
#[derive(Debug, Clone, Copy)]
pub struct VidstabParams {
    /// `vidstabtransform` smoothing window in frames (higher = glassier glide).
    pub smoothing: u32,
    /// `vidstabdetect` shakiness estimate (1-10).
    pub shakiness: u32,
    /// `vidstabdetect` accuracy (1-15).
    pub accuracy: u32,
}

impl Default for VidstabParams {
    fn default() -> Self {
        Self {
            smoothing: 20,
            shakiness: 8,
            accuracy: 15,
        }
    }
}

/// Encoder settings for the stabilized output, mirrored from the requested
/// final encode so `--quality`/`--bitrate`/`--threads` are honored.
#[derive(Debug, Clone, Copy)]
pub struct EncodeOpts<'a> {
    pub codec: &'a str,
    pub rate: Option<RateControl>,
    pub threads: Option<usize>,
}

/// Check that the `ffmpeg` on `PATH` has the filters of both passes, which not
/// every build does.
pub(crate) fn ensure_vidstab_filters() -> Result<()> {
    let listing = filter_listing()?;
    ensure!(
        ["vidstabdetect", "vidstabtransform"]
            .iter()
            .all(|filter| listed(&listing, filter)),
        "Stabilization needs an ffmpeg built with vid.stab (--enable-libvidstab), and the ffmpeg \
         on PATH does not have it. With Homebrew, install `ffmpeg-full` and add its `bin` folder \
         to PATH. Or run without stabilization (--no-stabilize)."
    );
    Ok(())
}

/// The trailing filename of a path (for referencing a `.trf` by name from the
/// ffmpeg working directory), falling back to the full path string.
fn file_name_str(path: &Path) -> String {
    path.file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| path.to_string_lossy().into_owned())
}

/// The directory to run ffmpeg from for a `.trf` path: its parent, unless that
/// is empty (a bare filename), in which case `None`.
fn work_dir(path: &Path) -> Option<&Path> {
    match path.parent() {
        Some(p) if !p.as_os_str().is_empty() => Some(p),
        _ => None,
    }
}

/// Count the video frames in a file by counting demuxed packets, or `None` when
/// the file is missing/unreadable (e.g. a truncated file from a crashed encode)
/// or [`interrupt_flag`](crate::interrupt_flag) is set: this reads the whole
/// file, which takes a while for a long one.
///
/// Counting packets (one per coded frame for the codecs used here) is
/// container-agnostic and fast — unlike `nb_frames`, which Matroska does not
/// populate (our stabilization intermediates are `.mkv`).
pub fn frame_count(path: &Path) -> Option<u64> {
    count_packets(path).ok()
}

/// Pass 1: detect camera motion into a transforms file (`.trf`).
///
/// Detection runs on a brightness-normalized copy so exposure changes do not
/// register as motion. Retried until the `.trf` is written non-empty. An error
/// that FFmpeg reports itself is final.
pub fn detect(input: &Path, trf: &Path, params: &VidstabParams, attempts: u32) -> Result<()> {
    detect_with(input, trf, params, attempts, |_, _| {})
}

/// [`detect`] with a callback as that of [`FFmpegCommand::execute`].
pub(crate) fn detect_with(
    input: &Path,
    trf: &Path,
    params: &VidstabParams,
    attempts: u32,
    progress: impl Fn(f64, String) + Clone + Send + 'static,
) -> Result<()> {
    // Reference the .trf by filename and run from its directory, so an absolute
    // path with colons/backslashes (e.g. a Windows temp dir) never reaches the
    // filtergraph parser (which mis-parses such paths even when escaped/quoted).
    //
    // `normalize` puts out packed RGB. In that, vid.stab up to 1.1.2 finds no
    // motion, or fails an assertion, as in Ubuntu's build. Luma is all it reads.
    let vf = format!(
        "normalize=smoothing=0,format=yuv444p,vidstabdetect=shakiness={shakiness}:accuracy={accuracy}:result={name}",
        shakiness = params.shakiness,
        accuracy = params.accuracy,
        name = file_name_str(trf),
    );
    // Absolutize input now: ffmpeg runs from the .trf directory below, so a
    // relative input would otherwise resolve against that, not the caller's cwd.
    let input_abs = absolutize(input);
    let film = map_film(&probe(&input_abs)?.film);
    let mut reason = anyhow!("no motion data was written");
    for attempt in 1..=attempts {
        if let Err(e) = std::fs::remove_file(trf)
            && trf.exists()
        {
            log::debug!("could not remove stale trf {trf}: {e}", trf = trf.display());
        }
        let mut command = tool("ffmpeg");
        if let Some(dir) = work_dir(trf) {
            command.current_dir(dir);
        }
        command
            .args(["-y", "-hide_banner"])
            .args(PROGRESS)
            .arg("-i")
            .arg(&input_abs)
            .args(&film)
            .args(["-vf", &vf, "-f", "null", "-"]);
        let length = Length::Inputs {
            count: 1,
            speed: 1.0,
        };
        let ran = follow(&mut command, length, progress.clone());
        ensure_not_interrupted()?;
        let wrote = trf.metadata().map(|m| m.len() > 0).unwrap_or(false);
        match ran {
            Ok(()) if wrote => return Ok(()),
            Ok(()) => {}
            Err(e) if may_recover(&e) => reason = e,
            Err(e) => {
                return Err(e.context(format!(
                    "vidstabdetect failed for {path}",
                    path = input.display()
                )));
            }
        }
        log::warn!(
            "vidstabdetect attempt {attempt}/{attempts} failed for {path}; retrying",
            path = input.display()
        );
    }
    Err(reason.context(format!(
        "vidstabdetect failed for {path} after {attempts} attempts",
        path = input.display()
    )))
}

/// Options that keep every frame of an MP4 or MOV, at its own time. Left to itself,
/// FFmpeg before 7.0 makes the rate constant: it repeats frames, and leaves others
/// out. Not for every format: MXF, for one, has no times, and would play too fast.
fn keep_frames(output: &Path) -> Vec<String> {
    if !is_mp4_family(output) {
        return Vec::new();
    }
    // FFmpeg 5.1 brought a new name for the option, and 9.1 ends without it.
    let known = tool("ffmpeg")
        .args(["-fps_mode", "passthrough", "-version"])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|status| status.success());
    let option = if known { "-fps_mode" } else { "-vsync" };
    vec![option.to_string(), "passthrough".to_string()]
}

/// Pass 2: warp the frames with the detected transforms and encode.
///
/// Retried until the output's frame count matches the input — guarding against
/// intermittent filter/encoder crashes that leave a truncated file. An error that
/// FFmpeg reports itself is final.
pub fn transform(
    input: &Path,
    output: &Path,
    trf: &Path,
    enc: &EncodeOpts,
    params: &VidstabParams,
    attempts: u32,
) -> Result<()> {
    transform_with(input, output, trf, None, enc, params, attempts, |_, _| {})
}

/// [`transform`] with a callback as that of [`FFmpegCommand::execute`], and the
/// `metadata` of the clip that `input` was made of (see `Probe::metadata`).
#[allow(clippy::too_many_arguments)]
pub(crate) fn transform_with(
    input: &Path,
    output: &Path,
    trf: &Path,
    metadata: Option<&PathBuf>,
    enc: &EncodeOpts,
    params: &VidstabParams,
    attempts: u32,
    progress: impl Fn(f64, String) + Clone + Send + 'static,
) -> Result<()> {
    // Absolutize input/output now: ffmpeg runs from the .trf directory below,
    // so relative paths would otherwise resolve against that, not the cwd.
    let input_abs = absolutize(input);
    let film = probe(&input_abs)?.film;
    let want = count_packets(&input_abs)?;
    // optzoom=1 crops just enough to hide the stabilization borders; the unsharp
    // counters the softening introduced by the warp interpolation. The trailing
    // format is added by FFmpegCommand for encoder compatibility. The .trf is
    // referenced by filename (with current_dir) to dodge filtergraph path
    // escaping; the output is absolutized so current_dir doesn't redirect it.
    //
    // `copy` gives the filter frames of its own. The decoder still uses some of
    // those it hands out, and when the filter gets both kinds, vid.stab writes
    // over the wrong ones: single frames jump, differently in every run.
    // vid.stab up to 1.1.2 needs this; it is fixed upstream after that.
    let vf = format!(
        "copy,vidstabtransform=input={name}:smoothing={smoothing}:optzoom=1:interpol=bicubic,\
         unsharp=5:5:0.6:3:3:0.3",
        name = file_name_str(trf),
        smoothing = params.smoothing,
    );
    let output_abs = absolutize(output);
    let keep_frames = keep_frames(&output_abs);
    let mut reason = anyhow!("the output is not complete");
    for attempt in 1..=attempts {
        let mut cmd = FFmpegCommand::new(&input_abs, &output_abs)
            .video_filter(&vf)
            .films(vec![film.clone()])
            .video_codec(enc.codec)
            .rate_control(enc.rate)
            .custom_args(keep_frames.clone())
            .video_only()
            .overwrite();
        if let Some(dir) = work_dir(trf) {
            cmd = cmd.current_dir(dir);
        }
        if let Some(threads) = enc.threads {
            cmd = cmd.threads(threads);
        }
        if let Some(metadata) = metadata {
            cmd = cmd.metadata(metadata);
        }
        let ran = cmd.execute(progress.clone());
        let got = frame_count(&output_abs);
        ensure_not_interrupted()?;
        match ran {
            Ok(()) if got == Some(want) => return Ok(()),
            Ok(()) => {}
            Err(e) if may_recover(&e) => reason = e,
            Err(e) => {
                return Err(e.context(format!(
                    "vidstabtransform failed for {path}",
                    path = input.display()
                )));
            }
        }
        log::warn!(
            "vidstabtransform attempt {attempt}/{attempts} for {path}: expected {want} frames, got {got:?}; retrying",
            path = input.display()
        );
    }
    Err(reason.context(format!(
        "vidstabtransform failed for {path} after {attempts} attempts",
        path = input.display()
    )))
}

/// Concatenate already-encoded segments (same codec/params) without re-encoding,
/// via ffmpeg's concat demuxer.
///
/// ffmpeg runs from the segments' directory and references each by filename, so
/// segment/list paths (which may sit under a TMPDIR with spaces, quotes,
/// backslashes, or non-UTF-8 bytes) never need ffconcat escaping. The list lives
/// in that same per-run temp dir, so concurrent runs don't share it. The output
/// is absolutized so the working-directory change can't redirect it.
pub fn concat(segments: &[PathBuf], output: &Path) -> Result<()> {
    concat_with(segments, output, None, 0.0, |_, _| {})
}

/// [`concat`] with a callback as that of [`FFmpegCommand::execute`], for an
/// output of `total` seconds, or 0 if that is unknown. With `metadata` (see
/// `Probe::metadata`), the segments are ours: pictures of our own encoder.
pub(crate) fn concat_with(
    segments: &[PathBuf],
    output: &Path,
    metadata: Option<&Path>,
    total: f64,
    progress: impl Fn(f64, String) + Send + 'static,
) -> Result<()> {
    if segments.is_empty() {
        bail!("no segments to concat");
    }
    // We reference segments by filename and run from one directory, so they must
    // all live in it; otherwise a basename could resolve to the wrong file.
    let parent0 = segments[0].parent();
    if segments.iter().any(|s| s.parent() != parent0) {
        bail!("all concat segments must be in the same directory");
    }
    let dir = work_dir(&segments[0]).unwrap_or(Path::new("."));
    let list = dir.join("concat-list.txt");
    let mut body = String::new();
    for seg in segments {
        body.push_str(&format!("file '{name}'\n", name = file_name_str(seg)));
    }
    std::fs::write(&list, &body)?;

    let output_abs = absolutize(output);
    let mut cmd = tool("ffmpeg");
    cmd.current_dir(dir)
        .args(["-y", "-hide_banner", "-loglevel", "error"]);
    cmd.args(PROGRESS)
        .args(["-f", "concat", "-safe", "0", "-i", "concat-list.txt"]);
    if let Some(metadata) = metadata {
        cmd.args(["-f", "ffmetadata", "-i"]);
        cmd.arg(absolutize(metadata)).args(["-map", "0:v"]);
        if probe(&absolutize(&segments[0]))?.is_hevc {
            cmd.args(hevc_tag(&output_abs));
        }
    }
    cmd.args(["-c", "copy"]);
    cmd.args(metadata_of(metadata.iter().count(), &output_abs));
    let joined = follow(cmd.arg(&output_abs), Length::Seconds(total), progress);
    if let Err(e) = std::fs::remove_file(&list) {
        log::debug!(
            "could not remove concat list {list}: {e}",
            list = list.display()
        );
    }
    joined.context("concat failed")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_params_match_tuned_values() {
        let p = VidstabParams::default();
        assert_eq!((p.smoothing, p.shakiness, p.accuracy), (20, 8, 15));
    }

    #[test]
    fn frame_count_of_missing_file_is_none() {
        assert_eq!(frame_count(Path::new("/no/such/file.mp4")), None);
    }

    #[test]
    fn concat_rejects_empty_segment_list() {
        let r = concat(&[], Path::new("/tmp/out.mp4"));
        assert!(r.is_err(), "empty segment list must error");
    }

    #[test]
    fn concat_rejects_segments_from_different_dirs() {
        // Referencing by basename from one dir would resolve the wrong file.
        let segs = vec![PathBuf::from("/a/x.mkv"), PathBuf::from("/b/y.mkv")];
        assert!(concat(&segs, Path::new("/tmp/out.mp4")).is_err());
    }

    #[test]
    fn trf_is_referenced_by_bare_filename() {
        // The filter must reference the .trf by name (no directory), so an
        // absolute path with colons/backslashes never hits the filtergraph.
        let name = file_name_str(Path::new("/tmp/speedy-stab-1/t_0.trf"));
        assert_eq!(name, "t_0.trf");
        assert!(!name.contains('/') && !name.contains(':'), "name: {name}");
    }

    #[test]
    fn work_dir_is_the_parent_or_none() {
        assert_eq!(
            work_dir(Path::new("/tmp/speedy-stab-1/t_0.trf")),
            Some(Path::new("/tmp/speedy-stab-1"))
        );
        // A bare filename has no usable working directory.
        assert_eq!(work_dir(Path::new("t_0.trf")), None);
    }
}
