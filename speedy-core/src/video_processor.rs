use anyhow::{Context, Result, bail, ensure};
use std::fs::{Metadata, OpenOptions};
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use tempfile::TempDir;

use crate::color::{self, HdrGrade, SourceYuv};
use crate::ffmpeg_wrapper::{
    AddedSound, Probe, SPEEDS, SPEEDS_HELP, StitchAudio, absolutize, capture, count_packets,
    ensure_not_interrupted, first_picture, first_sound, is_no_verdict, map_film, probe, rate_value,
    sound_end, tool, video_span_from_packets,
};
use crate::progress::Bar;
use crate::stabilize::{self, VidstabParams};
use crate::{
    ColorPipeline, FFmpegCommand, InputColor, LutSpace, OutputColor, RateControl, VideoInfo,
    WorkingColor, check_ffmpeg, get_video_info,
};

/// x265 CRF used for HDR output when no quality is set: the result is an
/// upload master that the hosting platform re-encodes.
const HDR_DEFAULT_QUALITY: u8 = 18;
/// CRF used for Rec.709 output when no quality is set.
const SDR_DEFAULT_QUALITY: u8 = 23;

/// Start of the name of the directory a run encodes in before the finished file
/// is renamed to the output. A run that is killed leaves it behind, and so does
/// one that cannot do the renaming.
const OUTPUT_TEMP_PREFIX: &str = ".speedy-tmp-";

/// Whether `path` is named like the temporary directory of a run.
pub fn is_output_temp(path: &Path) -> bool {
    path.file_name()
        .is_some_and(|name| name.to_string_lossy().starts_with(OUTPUT_TEMP_PREFIX))
}

/// DJI's conversion LUTs from `luts/`, compiled in so installed binaries
/// (release archives, the Nix package) have them without a checkout.
const EMBEDDED_LUTS: [(&str, &str); 2] = [
    (
        "mavic4_pro_dlog_to_rec709.cube",
        include_str!("../../luts/mavic4_pro_dlog_to_rec709.cube"),
    ),
    (
        "dji_dlogm_to_rec709.cube",
        include_str!("../../luts/dji_dlogm_to_rec709.cube"),
    ),
];

/// Everything `ffprobe` (and the filesystem) contributes to a command, gathered
/// up front so that [`VideoProcessor::plan`] itself is a pure function.
#[derive(Debug, Clone)]
pub struct ProbedInputs {
    /// One entry per input clip, in order.
    pub infos: Vec<VideoInfo>,
    /// Common frame rate that stitched clips are normalized to.
    pub stitch_fps: String,
    /// Frame rate a speed change is resampled to, if any.
    pub target_fps: Option<String>,
    /// Rec.709 conversion LUT for the input colour, when one is installed.
    pub profile_lut: Option<PathBuf>,
}

/// The Rec.709 LUT of a log profile. A built-in one is a temp file that goes
/// away when this is dropped, so it has to outlive the ffmpeg that reads it.
struct ProfileLut {
    path: PathBuf,
    _temp: Option<TempDir>,
}

/// What the picture of a stabilized video was made of, for its sound: for each
/// clip what the probe says, the options that choose its picture, and the part
/// of the video that it became.
struct StabilizedParts {
    infos: Vec<VideoInfo>,
    streams: Vec<Vec<String>>,
    segments: Vec<PathBuf>,
    /// The usable sound tracks of a single clip, and when each starts.
    tracks: Vec<(usize, f64)>,
    temp: TempDir,
}

pub struct VideoProcessor {
    /// One or more input clips. When more than one is given they are stitched
    /// together (in order) into a single output via the concat filter, with each
    /// clip normalized to a common resolution first.
    inputs: Vec<PathBuf>,
    output_path: PathBuf,
    speed_multiplier: f64,
    /// `None` picks the default for the output colour (libx264 for Rec.709,
    /// libx265 for HDR).
    codec: Option<String>,
    /// Asked for explicitly; at most one of the two may be set.
    bitrate: Option<u32>,
    quality: Option<u8>,
    /// Used when neither is set. `None` picks the default CRF for the output
    /// colour.
    preset_rate: Option<RateControl>,
    contrast: f32,
    saturation: f32,
    color: ColorPipeline,
    /// Exposure in stops, applied in ACEScg. HDR route only.
    exposure: Option<f32>,
    lut_file: Option<PathBuf>,
    /// Colour space the LUT is declared to work in. Required for a LUT on the
    /// HDR route, where an undeclared (Rec.709) LUT would be wrong.
    lut_space: Option<LutSpace>,
    /// Set when a preset configured this processor.
    preset_applied: bool,
    hw_accel: bool,
    threads: Option<usize>,
    stabilize: bool,
    auto_rotate: bool,
    denoise: Option<u8>,
    sharpen: Option<f32>,
    scale: Option<String>,
    vibrance: Option<f32>,
    curves: Option<String>,
    hue_shift: Option<f32>,
    color_balance: Option<String>,
    selective_color: Option<String>,
    /// Target output frame rate used when the speed is changed. `None` defaults
    /// to the source frame rate, which makes a speed-up drop frames instead of
    /// inflating the frame rate.
    output_fps: Option<String>,
    /// Haze-removal strength (~0.5 medium, 1.0 strong). `None` disables it.
    dehaze: Option<f32>,
    /// vidstab smoothing window (frames) used when `stabilize` is set. `None`
    /// uses the tuned default.
    stabilize_smoothing: Option<u32>,
}

impl VideoProcessor {
    pub fn new(input: impl AsRef<Path>, output: impl AsRef<Path>) -> Self {
        Self::new_multi(vec![input.as_ref().to_path_buf()], output)
    }

    /// Create a processor that stitches multiple input clips into one output.
    /// The clips are concatenated in the order given.
    pub fn new_multi(inputs: Vec<PathBuf>, output: impl AsRef<Path>) -> Self {
        Self {
            inputs,
            output_path: output.as_ref().to_path_buf(),
            speed_multiplier: 1.0,
            codec: None,
            bitrate: None,
            quality: None,
            preset_rate: None,
            contrast: 1.0,
            saturation: 1.0,
            color: ColorPipeline::default(),
            exposure: None,
            lut_file: None,
            lut_space: None,
            preset_applied: false,
            hw_accel: false,
            threads: None,
            stabilize: false,
            auto_rotate: true,
            denoise: None,
            sharpen: None,
            scale: None,
            vibrance: None,
            curves: None,
            hue_shift: None,
            color_balance: None,
            selective_color: None,
            output_fps: None,
            dehaze: None,
            stabilize_smoothing: None,
        }
    }

    pub fn speed(mut self, multiplier: f64) -> Self {
        self.speed_multiplier = multiplier;
        self
    }

    /// Set the target output frame rate used when the speed is changed (e.g.
    /// `"30"` or `"30000/1001"`). Defaults to the source frame rate, so a
    /// speed-up drops frames rather than producing a higher-fps file.
    pub fn output_fps(mut self, fps: &str) -> Self {
        self.output_fps = Some(fps.to_string());
        self
    }

    /// Enable haze removal at the given strength (~0.5 medium, 1.0 strong).
    /// Pulls the black point, adds contrast, and restores saturation/vibrance.
    pub fn dehaze(mut self, strength: f32) -> Self {
        self.dehaze = Some(strength);
        self
    }

    /// Set the vidstab smoothing window (frames) used when stabilization is
    /// enabled. Higher is a glassier glide; lower follows the camera more.
    pub fn stabilize_smoothing(mut self, frames: u32) -> Self {
        self.stabilize_smoothing = Some(frames);
        self
    }

    pub fn codec(mut self, codec: &str) -> Self {
        self.codec = Some(
            match codec {
                "h264" => "libx264",
                "h265" | "hevc" => "libx265",
                "vp9" => "libvpx-vp9",
                "av1" => "libaom-av1",
                "prores" => "prores_ks",
                other => other,
            }
            .to_string(),
        );
        self
    }

    /// Average bitrate in Mbps, instead of a constant quality. Overrides a
    /// preset; refused together with [`quality`](Self::quality).
    pub fn bitrate(mut self, mbps: u32) -> Self {
        self.bitrate = Some(mbps);
        self
    }

    /// Constant quality (CRF). Overrides a preset; refused together with
    /// [`bitrate`](Self::bitrate).
    pub fn quality(mut self, crf: u8) -> Self {
        self.quality = Some(crf);
        self
    }

    pub fn contrast(mut self, value: f32) -> Self {
        self.contrast = value;
        self
    }

    pub fn saturation(mut self, value: f32) -> Self {
        self.saturation = value;
        self
    }

    /// Declare what the source footage is encoded as.
    pub fn input_color(mut self, input: InputColor) -> Self {
        self.color.input = input;
        self
    }

    /// Scene-referred working space of the HDR route.
    pub fn working_color(mut self, working: WorkingColor) -> Self {
        self.color.working = working;
        self
    }

    /// Choose the delivery colour. Rec.709 (the default) keeps the
    /// display-referred route; Rec.2100 HLG takes the ACES route and needs an
    /// ffmpeg with the `ocio` filter.
    pub fn output_color(mut self, output: OutputColor) -> Self {
        self.color.output = output;
        self
    }

    pub fn color_pipeline(mut self, color: ColorPipeline) -> Self {
        self.color = color;
        self
    }

    /// The colour pipeline as configured so far.
    pub fn color(&self) -> ColorPipeline {
        self.color
    }

    /// Exposure compensation in stops, applied as a linear gain in ACEScg.
    /// Only available with HDR output.
    pub fn exposure(mut self, stops: f32) -> Self {
        self.exposure = Some(stops);
        self
    }

    /// Declare the colour space the LUT works in (see [`LutSpace`]).
    pub fn lut_space(mut self, space: LutSpace) -> Self {
        self.lut_space = Some(space);
        self
    }

    pub(crate) fn mark_preset_applied(mut self) -> Self {
        self.preset_applied = true;
        self
    }

    pub(crate) fn preset_rate(mut self, rate: RateControl) -> Self {
        self.preset_rate = Some(rate);
        self
    }

    fn effective_codec(&self) -> &str {
        match &self.codec {
            Some(codec) => codec,
            None if self.color.is_hdr() => "libx265",
            None => "libx264",
        }
    }

    /// The one rate control of this run: the explicit one, else the preset's,
    /// else the default CRF. An explicit one the encoder would not act on is
    /// refused; a default is left out (`None`).
    fn effective_rate(&self) -> Result<Option<RateControl>> {
        let requested = match (self.quality, self.bitrate) {
            (Some(_), Some(_)) => bail!(
                "--quality and --bitrate cannot be combined: choose a constant quality or an average bitrate"
            ),
            (Some(crf), None) => Some(RateControl::Crf(crf)),
            (None, Some(mbps)) => Some(RateControl::Bitrate(mbps)),
            (None, None) => None,
        };
        let default = RateControl::Crf(if self.color.is_hdr() {
            HDR_DEFAULT_QUALITY
        } else {
            SDR_DEFAULT_QUALITY
        });
        let codec = self.effective_codec();
        let rate = requested.or(self.preset_rate).unwrap_or(default);
        if rate.suits(codec) {
            return Ok(Some(rate));
        }
        match requested {
            Some(RateControl::Crf(0)) if codec == "libsvtav1" => {
                bail!("--quality must be at least 1 with codec {codec}")
            }
            Some(RateControl::Crf(crf)) if RateControl::Crf(1).suits(codec) => {
                bail!("--quality {crf} is too high for codec {codec}")
            }
            Some(RateControl::Crf(_)) => bail!("--quality is not supported with codec {codec}"),
            Some(RateControl::Bitrate(0)) => bail!("--bitrate must be at least 1"),
            Some(RateControl::Bitrate(_)) => bail!("--bitrate has no effect with codec {codec}"),
            None => Ok(None),
        }
    }

    /// Check the configuration without touching any file or running ffmpeg.
    ///
    /// The HDR route is deliberately narrow: only operators that are defined in
    /// ACES and run on float RGB are allowed, and everything tuned for a
    /// Rec.709 image is refused rather than silently applied to the wrong
    /// signal.
    pub fn validate(&self) -> Result<()> {
        ensure!(
            SPEEDS.contains(&self.speed_multiplier),
            "Invalid speed {speed:?}; {SPEEDS_HELP}",
            speed = self.speed_multiplier
        );
        if let Some(frames) = self.stabilize_smoothing {
            ensure!(
                frames <= 1000,
                "Invalid --stabilize-smoothing {frames}; must be 1000 or less"
            );
        }
        if let Some(fps) = &self.output_fps {
            ensure!(
                self.speed_multiplier != 1.0,
                "--output-fps only applies when --speed changes the speed"
            );
            ensure!(
                rate_value(fps).is_some(),
                "Invalid --output-fps {fps:?}; expected a positive number like \"30\" or \"30000/1001\""
            );
        }
        if !self.color.is_hdr() {
            ensure!(
                self.exposure.is_none(),
                "--exposure is applied in ACEScg and is only available with HDR output (--output-color hlg)"
            );
            ensure!(
                self.lut_space.is_none(),
                "--lut-space only applies to HDR output (--output-color hlg); Rec.709 output applies the LUT as-is"
            );
            if let Some(spec) = &self.selective_color {
                validate_selective_color(spec)?;
            }
            if let Some(spec) = &self.curves {
                ensure!(
                    is_one_filter(spec),
                    "Malformed --curves {spec:?}; expected e.g. \"preset=lighter\" or \"red='0/0 0.5/0.6 1/1'\""
                );
            }
            if let Some(spec) = &self.color_balance {
                ensure!(
                    parse_color_balance(spec).is_some(),
                    "Malformed --color-balance {spec:?}; expected \"rs:gs:bs,rm:gm:bm,rh:gh:bh\", each value from -1 to 1"
                );
            }
            for (flag, value, min, max) in [
                ("--contrast", Some(self.contrast), 0.0, 2.0),
                ("--saturation", Some(self.saturation), 0.0, 2.0),
                ("--denoise", self.denoise.map(f32::from), 1.0, 10.0),
                ("--sharpen", self.sharpen, 0.1, 2.0),
                ("--vibrance", self.vibrance, -2.0, 2.0),
                ("--hue-shift", self.hue_shift, -180.0, 180.0),
            ] {
                if let Some(value) = value {
                    ensure!(
                        (min..=max).contains(&value),
                        "Invalid {flag} {value}; must be between {min} and {max}"
                    );
                }
            }
            self.validate_scale()?;
            self.effective_rate()?;
            return Ok(());
        }

        ensure!(
            self.color.input == InputColor::DjiDLogDGamut,
            "HDR output requires DJI D-Log/D-Gamut input (--input-color dji-dlog); {label} input has no HDR route",
            label = self.color.input.label()
        );
        ensure!(
            !self.preset_applied,
            "Presets are Rec.709 grades and cannot be used with HDR output"
        );
        ensure!(
            !self.stabilize,
            "HDR output requires a 10-bit-safe pipeline. The current vidstab backend is 8-bit only. Use --no-stabilize."
        );
        if let Some(strength) = self.dehaze {
            ensure!(
                (0.0..=1.0).contains(&strength),
                "Invalid --dehaze {strength} for HDR output; must be between 0.0 and 1.0"
            );
        }
        let rec709_only = [
            ("--curves", self.curves.is_some()),
            ("--vibrance", self.vibrance.is_some()),
            ("--selective-color", self.selective_color.is_some()),
            ("--hue-shift", self.hue_shift.is_some()),
            ("--color-balance", self.color_balance.is_some()),
            ("--denoise", self.denoise.is_some()),
            ("--sharpen", self.sharpen.is_some()),
        ];
        for (flag, set) in rec709_only {
            ensure!(
                !set,
                "{flag} is not available with HDR output: the HDR grade is limited to --exposure, --contrast, --saturation, --dehaze and an ACEScct --lut"
            );
        }
        ensure!(
            self.lut_file.is_none() || self.lut_space == Some(LutSpace::AcesCct),
            "--lut with HDR output must be an ACEScct LUT declared with --lut-space acescct; a Rec.709 LUT cannot be used on the HDR route"
        );

        let codec = self.effective_codec();
        if codec != "libx265" {
            if codec.contains("hevc") || codec.contains("265") {
                bail!(
                    "HDR output is only verified with the libx265 software encoder; {codec} is not supported. Use --codec h265."
                );
            }
            bail!("HDR output requires HEVC Main 10 (--codec h265); {codec} cannot carry it");
        }
        self.effective_rate()?;

        if let Some(stops) = self.exposure {
            ensure!(
                stops.is_finite() && stops.abs() <= 3.0,
                "Invalid --exposure {stops}; must be between -3 and 3 stops"
            );
        }
        ensure!(
            (0.3..=2.0).contains(&self.contrast),
            "Invalid --contrast {contrast} for HDR output; must be between 0.3 and 2.0",
            contrast = self.contrast
        );
        ensure!(
            (0.0..=2.0).contains(&self.saturation),
            "Invalid --saturation {saturation} for HDR output; must be between 0.0 and 2.0",
            saturation = self.saturation
        );
        self.validate_scale()
    }

    fn validate_scale(&self) -> Result<()> {
        if let Some(spec) = &self.scale {
            ensure!(
                parse_scale(spec).is_some(),
                "Malformed --scale {spec:?}; expected e.g. \"1920x1080\" or \"1920:-2\""
            );
        }
        Ok(())
    }

    pub fn lut(mut self, lut_file: impl AsRef<Path>) -> Self {
        self.lut_file = Some(lut_file.as_ref().to_path_buf());
        self
    }

    pub fn hardware_accel(mut self, enabled: bool) -> Self {
        self.hw_accel = enabled;
        self
    }

    pub fn threads(mut self, count: usize) -> Self {
        self.threads = Some(count);
        self
    }

    pub fn stabilize(mut self, enabled: bool) -> Self {
        self.stabilize = enabled;
        self
    }

    pub fn auto_rotate(mut self, enabled: bool) -> Self {
        self.auto_rotate = enabled;
        self
    }

    pub fn denoise(mut self, strength: u8) -> Self {
        self.denoise = Some(strength);
        self
    }

    pub fn sharpen(mut self, strength: f32) -> Self {
        self.sharpen = Some(strength);
        self
    }

    pub fn scale(mut self, scale_str: &str) -> Self {
        self.scale = Some(scale_str.to_string());
        self
    }

    pub fn vibrance(mut self, intensity: f32) -> Self {
        self.vibrance = Some(intensity);
        self
    }

    pub fn curves(mut self, curves: &str) -> Self {
        self.curves = Some(curves.to_string());
        self
    }

    pub fn hue_shift(mut self, degrees: f32) -> Self {
        self.hue_shift = Some(degrees);
        self
    }

    /// `"rs:gs:bs,rm:gm:bm,rh:gh:bh"`: shadows, midtones and highlights, each
    /// value from -1 to 1. [`validate`](Self::validate) refuses anything else.
    pub fn color_balance_str(mut self, balance: &str) -> Self {
        self.color_balance = Some(balance.to_string());
        self
    }

    pub fn selective_color(mut self, config: &str) -> Self {
        self.selective_color = Some(config.to_string());
        self
    }

    /// Get the appropriate LUT file for the color profile, if one is available.
    ///
    /// A `luts/` folder in the working directory wins; otherwise the DJI LUTs
    /// come from the copies compiled into the binary. A missing profile LUT is
    /// not fatal: we log a warning and skip the color conversion rather than
    /// aborting, letting the other preset adjustments still apply.
    /// A built-in one that cannot be written is: the user was promised it.
    fn get_profile_lut(&self) -> Result<Option<ProfileLut>> {
        let Some(lut_path) = self.profile_lut_path() else {
            return Ok(None);
        };
        if lut_path.is_file() {
            return Ok(Some(ProfileLut {
                path: lut_path,
                _temp: None,
            }));
        }
        let built_in = EMBEDDED_LUTS
            .iter()
            .find(|(name, _)| lut_path.ends_with(name));
        if let Some((name, content)) = built_in {
            let lut = write_lut(name, content)
                .with_context(|| format!("Could not write out the built-in LUT {name}"))?;
            return Ok(Some(lut));
        }
        log::warn!(
            "{label} LUT not found at {path}; skipping color conversion",
            label = self.color.input.label(),
            path = lut_path.display()
        );
        Ok(None)
    }

    /// The profile LUT to apply, looked up only when it would be used: an
    /// explicit `--lut` replaces it, and the HDR route never takes a Rec.709
    /// LUT.
    fn wanted_profile_lut(&self) -> Result<Option<ProfileLut>> {
        if self.lut_file.is_some() || self.color.is_hdr() {
            return Ok(None);
        }
        self.get_profile_lut()
    }

    /// Where a local Rec.709 conversion LUT for the input colour is looked for
    /// (relative to the working directory), whether or not it is there.
    pub fn profile_lut_path(&self) -> Option<PathBuf> {
        let path = match self.color.input {
            InputColor::DjiDLogDGamut => "luts/mavic4_pro_dlog_to_rec709.cube",
            InputColor::DjiDLogM => "luts/dji_dlogm_to_rec709.cube",
            InputColor::SLog => "luts/sony_slog_to_rec709.cube",
            InputColor::CLog => "luts/canon_clog_to_rec709.cube",
            InputColor::VLog => "luts/panasonic_vlog_to_rec709.cube",
            InputColor::FLog => "luts/fujifilm_flog_to_rec709.cube",
            InputColor::Standard => return None,
        };
        Some(PathBuf::from(path))
    }

    /// Process the video using FFmpeg CLI
    pub fn process(&self) -> Result<()> {
        // Guard the indexing below: library callers can construct an empty
        // processor via `new_multi`, which the CLI never does.
        if self.inputs.is_empty() {
            anyhow::bail!("No input files provided");
        }

        // Refuse an unsupported configuration before any ffmpeg work.
        self.validate()?;
        let old = self.check_output()?;
        if let Some(lut) = &self.lut_file {
            std::fs::metadata(lut)
                .with_context(|| format!("Cannot use the LUT {lut}", lut = lut.display()))?;
        }

        // Check FFmpeg availability
        let ffmpeg_version = check_ffmpeg()?;
        log::info!("Using FFmpeg version: {}", ffmpeg_version);
        if self.color.is_hdr() {
            color::ensure_ocio_filter()?;
        }
        if self.stabilize {
            stabilize::ensure_vidstab_filters()?;
        }

        log::info!("Analyzing input video...");
        let probes = self
            .inputs
            .iter()
            .map(|path| probe(path))
            .collect::<Result<Vec<_>>>()?;
        for (path, clip) in self.inputs.iter().zip(&probes) {
            clip.ensure_whole(path)?;
        }
        if probes.len() > 1 {
            // Not a matter of the sound, which is looked at first.
            let infos: Vec<_> = probes.iter().map(|clip| clip.info.clone()).collect();
            self.common_dimensions(&infos)?;
            self.stitch_rate(&probes[0])?;
        }
        let info = &probes[0].info;
        log::info!(
            "Video info: {}x{}, {:.2} fps, {:.2}s duration, rotation: {}°, audio: {}",
            info.width,
            info.height,
            info.fps,
            info.duration,
            info.rotation,
            if info.has_audio { "yes" } else { "no" }
        );

        // Smoothing only affects the stabilization path; warn if it's a no-op
        // here, where the effective stabilize state (incl. presets) is known.
        if self.stabilize_smoothing.is_some() && !self.stabilize {
            log::warn!("stabilize_smoothing has no effect without stabilization enabled");
        }

        if probes.len() > 1 && probes.iter().any(|clip| clip.sound_tracks > 1) {
            log::warn!("Only the first sound track of each clip is used in a stitch");
        }

        let profile_lut = self.wanted_profile_lut()?;
        let profile_lut = profile_lut.as_ref().map(|lut| lut.path.as_path());
        let (staging, encoded) = self.create_staging()?;

        // Stabilization needs a different pipeline (per-clip, two-pass vidstab),
        // so route it out before building the single stitch/grade command.
        let bar = if self.stabilize {
            let sound = probes.iter().any(|clip| clip.info.has_audio);
            let steps = 3 * probes.len() + usize::from(probes.len() > 1) + usize::from(sound);
            let bar = Bar::new(steps)?;
            self.check_format(&probes, &encoded)?;
            let parts = self.encode_stabilized(&probes, profile_lut, &encoded, &bar)?;
            if let Err(e) = self.add_stabilized_sound(parts, &encoded, &bar) {
                ensure_not_interrupted()?;
                // As below.
                let _ = staging.keep();
                return Err(e.context(format!(
                    "The picture is finished, but the sound could not be added to it. It is kept without sound as {kept}",
                    kept = encoded.display()
                )));
            }
            bar
        } else {
            let bar = Bar::new(1)?;
            self.encode(probes, profile_lut, &encoded, &bar)?;
            bar
        };
        // This can take a while, in which the run may still be interrupted.
        let stored = store(&encoded);
        ensure_not_interrupted()?;
        if let Err(e) = stored.and_then(|()| self.publish(&encoded, old.as_ref())) {
            // Hours of work, maybe: leave it to the user, not to the clean-up.
            let _ = staging.keep();
            return Err(e.context(format!(
                "The video is finished, but could not be moved to {output}. It is kept as {kept} (if that folder was moved, look there for {OUTPUT_TEMP_PREFIX}*)",
                output = self.output_path.display(),
                kept = encoded.display()
            )));
        }
        bar.finish();
        if let Err(e) = staging.close() {
            log::warn!("Could not remove the temporary directory: {e}");
        }

        log::info!("Video processing completed successfully!");
        log::info!("Output saved to: {:?}", self.output_path);
        Ok(())
    }

    /// The unstabilized route: one ffmpeg command, written to `output`. Sound
    /// must not stop it: if that is why it fails, a stitch is made without. A single
    /// clip then keeps the tracks that can be used, or as many as the format takes.
    fn encode(
        &self,
        mut probes: Vec<Probe>,
        profile_lut: Option<&Path>,
        output: &Path,
        bar: &Bar,
    ) -> Result<()> {
        let command = |probes: &[Probe]| self.command(probes, profile_lut, output);
        let run = |cmd: &FFmpegCommand| cmd.execute(bar.step("Processing"));
        let has_sound = |probes: &[Probe]| probes.iter().any(|clip| clip.info.has_audio);
        if probes.len() > 1 {
            if has_sound(&probes) {
                let error = match self.prepare_stitch_audio(&mut probes) {
                    Ok(()) if !has_sound(&probes) => None,
                    Ok(()) => {
                        let cmd = command(&probes)?;
                        let Err(e) = run(&cmd) else { return Ok(()) };
                        ensure_not_interrupted()?;
                        if !cmd.sound_is_to_blame(&e) {
                            return Err(e);
                        }
                        Some(e)
                    }
                    Err(e) if is_no_verdict(&e) => {
                        ensure_not_interrupted()?;
                        return Err(e);
                    }
                    Err(e) => Some(e),
                };
                if let Some(e) = error {
                    ensure_not_interrupted()?;
                    log::warn!("Stitching with sound failed; stitching without it: {e:#}");
                    bar.restart();
                    probes
                        .iter_mut()
                        .for_each(|clip| clip.info.has_audio = false);
                    return run(&command(&probes)?).with_context(|| {
                        format!("Stitching failed with sound ({e:#}) and without")
                    });
                }
            }
            return run(&command(&probes)?);
        }

        let mut cmd = command(&probes)?;
        let plain = cmd.is_plain();
        let count = probes[0].sound_tracks;
        // Left alone, FFmpeg takes one track, or none for a format without sound.
        let is_ours = !plain || count > 1 && probes[0].is_simple;
        if is_ours {
            cmd = cmd.sound_tracks((0..count).collect());
        } else if count > 1 {
            log::warn!(
                "Only one of the {count} sound tracks is kept: without an adjustment, FFmpeg chooses what to keep of a file that also has subtitles or more than one picture"
            );
        }
        let Err(mut error) = run(&cmd) else {
            // FFmpeg leaves out a track of which it could not decode anything, and all
            // of them if the format has no sound.
            match probe(output).map(|made| made.sound_tracks) {
                Ok(0) if count > 0 => log::warn!("The output has no sound"),
                Ok(kept) if is_ours && kept < count => {
                    log::warn!("Only {kept} of the {count} sound tracks had sound to keep");
                }
                _ => {}
            }
            return Ok(());
        };
        ensure_not_interrupted()?;
        // Without a filter FFmpeg can do with less, such as no picture in a WAV.
        let is_to_blame = |cmd: &FFmpegCommand, error: &anyhow::Error| {
            plain && !is_no_verdict(error) || cmd.sound_is_to_blame(error)
        };
        if count == 0 || !is_to_blame(&cmd, &error) {
            return Err(error);
        }
        let usable = check_sound(&self.inputs[0], &mut probes[0].info, count)?;
        let usable: Vec<_> = usable.into_iter().map(|(track, _)| track).collect();
        let base = command(&probes)?;
        let mut others = Vec::new();
        if usable.is_empty() {
            others.push(base.video_only());
        } else {
            let unusable: Vec<_> = (0..count).filter(|track| !usable.contains(track)).collect();
            if is_ours && !unusable.is_empty() {
                others.push(base.clone().sound_tracks(usable.clone()));
            }
            if !plain && usable.len() > 1 {
                others.push(base.sound_tracks(usable[..1].to_vec()));
            } else if plain && (is_ours || !unusable.is_empty()) {
                others.push(base.without_sound_tracks(unusable));
            }
        }
        let last = others.len().saturating_sub(1);
        for (i, other) in others.into_iter().enumerate() {
            if i > 0 && !is_to_blame(&cmd, &error) {
                break;
            }
            if i == last && is_ours && !usable.is_empty() && (plain || usable.len() > 1) {
                log::warn!("Only one of the {count} sound tracks is kept, if any: {error:#}");
            }
            cmd = other;
            bar.restart();
            let Err(e) = run(&cmd) else { return Ok(()) };
            error = e;
            ensure_not_interrupted()?;
        }
        Err(error)
    }

    /// The command of [`encode`](Self::encode), but for the choice of sound tracks.
    fn command(
        &self,
        probes: &[Probe],
        profile_lut: Option<&Path>,
        output: &Path,
    ) -> Result<FFmpegCommand> {
        let stitch_fps = match probes {
            [_] => String::new(),
            _ => self.stitch_rate(&probes[0])?,
        };
        Ok(self
            .plan(&ProbedInputs {
                infos: probes.iter().map(|clip| clip.info.clone()).collect(),
                stitch_fps,
                target_fps: self.target_fps(&probes[0]),
                profile_lut: profile_lut.map(Path::to_path_buf),
            })?
            .films(probes.iter().map(|clip| clip.film.clone()).collect())
            .output(output))
    }

    /// Complete what the probe says about the sound and the picture of stitched
    /// clips. A clip whose sound cannot be used becomes silent, with a warning.
    fn prepare_stitch_audio(&self, probes: &mut [Probe]) -> Result<()> {
        for (path, Probe { info, film, .. }) in self.inputs.iter().zip(probes) {
            let duration = match info.video_duration {
                Some(duration) => duration,
                None => {
                    let frame_duration = if info.fps > 0.0 { 1.0 / info.fps } else { 0.0 };
                    let (start, duration) = video_span_from_packets(path, film, frame_duration)?;
                    // The reported start can be later than the earliest packet.
                    info.video_start = Some(start);
                    duration
                }
            };
            let picture = start_of_picture(path, &map_film(film))?;
            // The picture is shorter by what cannot be decoded, with sound or without.
            let lost = picture - info.video_start.unwrap_or(picture);
            info.video_duration = Some(duration - lost.max(0.0));
            info.video_start = Some(picture);
            check_sound(path, info, usize::from(info.has_audio))?;
        }
        Ok(())
    }

    /// Check that the output path is free, or a regular file that is safe to
    /// replace, and return the metadata of that file. Inputs are compared as
    /// files, not as names, so `..`, symlinks and hard links are caught too.
    fn check_output(&self) -> Result<Option<Metadata>> {
        let path = &self.output_path;
        let output = path.display();
        ensure!(
            !is_output_temp(path),
            "Output {output} is named like speedy's own temporary files ({OUTPUT_TEMP_PREFIX}*); choose another name"
        );
        ensure!(
            path.extension().is_some_and(|ext| !ext.is_empty()),
            "Output {output} needs an extension that tells the format, such as .mp4"
        );
        // Their other files would be named after the temporary one.
        let playlist = path
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("m3u8") || ext.eq_ignore_ascii_case("mpd"));
        ensure!(
            !playlist,
            "Output {output} would be a playlist with separate segment files, which is not supported; choose a single-file format such as .mp4"
        );
        if path.is_file() {
            for input in &self.inputs {
                let same = match same_file::is_same_file(input, path) {
                    // An input that is gone is not the output.
                    Err(e) if e.kind() == ErrorKind::NotFound => false,
                    same => same.with_context(|| {
                        format!(
                            "Could not compare input {input} with output {output}",
                            input = input.display()
                        )
                    })?,
                };
                ensure!(
                    !same,
                    "Output {output} is also an input ({input}) and would be overwritten; choose another output, or remove it if it is left over from an earlier run",
                    input = input.display()
                );
            }
        }
        let existing = match std::fs::symlink_metadata(path) {
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
            existing => existing.with_context(|| format!("Could not check output {output}"))?,
        };
        ensure!(
            existing.is_file(),
            "Output {output} exists and is not a regular file (it is a link, directory or device); choose another output"
        );
        let permissions = existing.permissions();
        ensure!(!permissions.readonly(), "Output {output} is read-only");
        // Those are the owner's, the group's and the others' rights. Only
        // opening the file tells ours: a rename needs none, and would replace
        // a file that someone else keeps in a shared directory.
        let mut options = OpenOptions::new();
        options.write(true);
        // Should it have become a link or a FIFO just now: fail, do not wait.
        #[cfg(unix)]
        std::os::unix::fs::OpenOptionsExt::custom_flags(
            &mut options,
            libc::O_NOFOLLOW | libc::O_NONBLOCK,
        );
        options
            .open(path)
            .with_context(|| format!("No write access to the existing output {output}"))?;
        Ok(Some(existing))
    }

    /// Create the directory this run encodes into, removed again when dropped,
    /// and name the file to write there. The directory is next to the output, so
    /// that the file can be renamed over it, and closed to others, so that they
    /// cannot put a link in the file's place before ffmpeg opens it. The file
    /// has the output's extension, from which ffmpeg picks the container.
    fn create_staging(&self) -> Result<(TempDir, PathBuf)> {
        let output = absolutize(&self.output_path);
        let parent = output
            .parent()
            .with_context(|| format!("Invalid output path {path}", path = output.display()))?;
        let staging = private_temp_dir(OUTPUT_TEMP_PREFIX, parent)?;
        let mut file = staging.path().join("out");
        if let Some(extension) = output.extension() {
            file.set_extension(extension);
        }
        Ok((staging, file))
    }

    /// Move the finished encode to the output path in one step, if what is there is
    /// still the `old` file that was there at the start, or nothing.
    fn publish(&self, finished: &Path, old: Option<&Metadata>) -> Result<()> {
        // Look again: the encode may have taken hours. Somebody may have moved a
        // file there, even an input, of which that is then the only copy.
        let now = self.check_output()?;
        let state = |file: &Metadata| (file.len(), file.modified().ok());
        ensure!(
            now.is_none() || now.as_ref().map(state) == old.map(state),
            "{output} is not the file that was there when the run started, or that has changed",
            output = self.output_path.display()
        );
        if let Some(old) = now {
            copy_access(&self.output_path, &old, finished)
                .context("Failed to copy the permissions of the old output")?;
        }
        std::fs::rename(finished, &self.output_path).with_context(|| {
            format!(
                "Failed to move the finished video to {output}",
                output = self.output_path.display()
            )
        })
    }

    /// Build the single ffmpeg command for an unstabilized run from already
    /// probed inputs. Pure: no file or process is touched, so the argument
    /// vector can be inspected (and is pinned by tests).
    pub fn plan(&self, probed: &ProbedInputs) -> Result<FFmpegCommand> {
        self.validate()?;
        ensure!(
            probed.infos.len() == self.inputs.len() && !self.inputs.is_empty(),
            "Expected probe results for {inputs} input(s), got {infos}",
            inputs = self.inputs.len(),
            infos = probed.infos.len()
        );
        let stitch_fps = (self.inputs.len() > 1).then_some(&probed.stitch_fps);
        for rate in stitch_fps.into_iter().chain(&probed.target_fps) {
            ensure!(rate_value(rate).is_some(), "Invalid frame rate {rate:?}");
        }
        let info = &probed.infos[0];
        let has_audio = probed.infos.iter().any(|clip| clip.has_audio);

        let stitch_plan = if self.inputs.len() > 1 {
            let infos = &probed.infos;
            let total = total_length(infos);
            let (width, height) = self.common_dimensions(infos)?;
            log::info!(
                "Stitching {} clips ({total:.2}s total) at {width}x{height} into {:?}",
                self.inputs.len(),
                self.output_path
            );
            Some((width, height, total))
        } else {
            None
        };

        // Build FFmpeg command. In stitch mode all inputs are passed together;
        // otherwise just the single clip. Use absolute input/output paths so the
        // LUT working-directory trick (see apply_grade) can't redirect them.
        let abs_inputs: Vec<PathBuf> = self.inputs.iter().map(|p| absolutize(p)).collect();
        let abs_output = absolutize(&self.output_path);
        let mut cmd = if stitch_plan.is_some() {
            FFmpegCommand::new_multi(abs_inputs, &abs_output)
        } else {
            FFmpegCommand::new(&abs_inputs[0], &abs_output)
        }
        .video_codec(self.effective_codec())
        .rate_control(self.effective_rate()?)
        .overwrite()
        .preserve_metadata();

        let mut length = stitch_plan.map_or(info.duration, |(_, _, total)| total);
        cmd = cmd.total_duration(length / self.speed_multiplier);
        if let Some((width, height, _)) = stitch_plan {
            cmd = cmd.concat_normalize(width, height, &probed.stitch_fps);
            if has_audio {
                let fps = rate_value(&probed.stitch_fps).context("Invalid stitch frame rate")?;
                let clips = self
                    .inputs
                    .iter()
                    .zip(&probed.infos)
                    .map(|(path, clip)| {
                        let duration = clip.video_duration.with_context(|| {
                            format!("Missing picture duration for {path}", path = path.display())
                        })?;
                        Ok(StitchAudio {
                            track: 0,
                            offset: clip.has_audio.then(|| clip.audio_offset()),
                            duration: (duration * fps).round().max(1.0) / fps,
                        })
                    })
                    .collect::<Result<Vec<_>>>()?;
                length = clips.iter().map(|clip| clip.duration).sum();
                cmd = cmd.concat_audio(clips);
            }
        } else if info.has_audio && self.speed_multiplier != 1.0 {
            cmd = cmd.pad_audio_start();
        }

        // Set threads if specified
        if let Some(threads) = self.threads {
            cmd = cmd.threads(threads);
        }

        // Hardware acceleration
        if self.hw_accel {
            // Try to detect best hardware acceleration method
            #[cfg(target_os = "linux")]
            {
                cmd = cmd.hardware_accel("vaapi");
            }
            #[cfg(target_os = "macos")]
            {
                cmd = cmd.hardware_accel("videotoolbox");
            }
            #[cfg(target_os = "windows")]
            {
                cmd = cmd.hardware_accel("dxva2");
            }
        }

        let target_fps = probed.target_fps.as_deref();
        let cmd = if self.color.is_hdr() {
            self.apply_hdr_grade(cmd, &probed.infos, target_fps)?
        } else {
            // Apply the grade: speed, LUT, dehaze, colour, rotation, scaling, etc.
            self.apply_grade(cmd, has_audio, target_fps, probed.profile_lut.as_deref())
        };
        Ok(match sound_end(length, self.speed_multiplier) {
            Some(end) if has_audio => cmd.audio_filter(&end),
            _ => cmd,
        })
    }

    /// The HDR route: geometry on the camera's own 10-bit YUV first (so the
    /// float colour work only touches pixels that survive), then the ACES chain
    /// from [`color::hdr_filters`], then explicit HLG signaling.
    fn apply_hdr_grade(
        &self,
        mut cmd: FFmpegCommand,
        infos: &[VideoInfo],
        target_fps: Option<&str>,
    ) -> Result<FFmpegCommand> {
        let info = &infos[0];
        let source =
            SourceYuv::from_tags(info.color_space.as_deref(), info.color_range.as_deref())?;
        // Stitched clips share one conversion to RGB after the join.
        for other in &infos[1..] {
            ensure!(
                SourceYuv::from_tags(other.color_space.as_deref(), other.color_range.as_deref())?
                    == source,
                "Stitched clips must share one YUV matrix and range for HDR output"
            );
        }
        if infos.len() > 1 {
            // Left to itself the concat filter converts every clip to the
            // first one's format and tags, guessing BT.601 for an untagged one.
            cmd = cmd.concat_input_pin(&color::stitch_input_pin(source));
        }

        if self.speed_multiplier != 1.0 {
            cmd = cmd.speed(
                self.speed_multiplier,
                infos.iter().any(|clip| clip.has_audio),
                target_fps,
            );
        }
        if !self.auto_rotate {
            cmd = cmd.disable_autorotate();
        }
        if let Some((width, height)) = self.scale.as_deref().and_then(parse_scale) {
            cmd = cmd.scale(width, height);
        }

        // Reference the LUT by basename from its own directory, as on the
        // Rec.709 route (see apply_grade).
        let lut_name = match &self.lut_file {
            Some(lut) => {
                if let Some(parent) = lut.parent().filter(|p| !p.as_os_str().is_empty()) {
                    cmd = cmd.current_dir(absolutize(parent));
                }
                let name = lut
                    .file_name()
                    .with_context(|| format!("Invalid LUT path: {path}", path = lut.display()))?;
                Some(name.to_string_lossy().into_owned())
            }
            None => None,
        };

        let grade = HdrGrade {
            exposure: self.exposure.unwrap_or(color::HLG_DEFAULT_EXPOSURE),
            contrast: self.contrast,
            saturation: self.saturation,
            dehaze: self.dehaze.unwrap_or(0.0),
            lut: lut_name.as_deref(),
        };
        for filter in color::hdr_filters(self.color.working, source, &grade) {
            cmd = cmd.video_filter(&filter);
        }
        Ok(cmd.custom_args(color::hlg_output_args()))
    }

    /// The frame rate a speed change is resampled to, if any: the given one, else
    /// the average rate of the first clip. That is the real one of a recording
    /// with a variable frame rate. The base rate can be far higher there, which
    /// would keep too many frames after a speed-up.
    fn target_fps(&self, clip: &Probe) -> Option<String> {
        if self.speed_multiplier == 1.0 {
            return None;
        }
        let real = || clip.average_rate.clone().or(clip.base_rate.clone());
        self.output_fps.clone().or_else(real)
    }

    /// The frame rate that stitched clips get: that of the first one. The base rate
    /// is exact for a constant rate. For a variable one it can be the finest time
    /// step, such as 1000 a second; then the average is the real rate.
    fn stitch_rate(&self, clip: &Probe) -> Result<String> {
        let value = |rate: &Option<String>| rate.as_deref().and_then(rate_value);
        let variable = matches!(
            (value(&clip.base_rate), value(&clip.average_rate)),
            (Some(base), Some(average)) if base > 120.0 && base > 1.5 * average
        );
        let base = clip.base_rate.clone().filter(|_| !variable);
        base.or_else(|| clip.average_rate.clone())
            .with_context(|| format!("The frame rate of {} is unknown", self.inputs[0].display()))
    }

    /// The frame stitched clips are fitted to: the smallest width and height across
    /// them, so nothing is upscaled, but even, as most encoders need it.
    fn common_dimensions(&self, infos: &[VideoInfo]) -> Result<(u32, u32)> {
        let mut frame = (u32::MAX, u32::MAX);
        for (path, info) in self.inputs.iter().zip(infos) {
            let (width, height) = target_dimensions(info, self.auto_rotate);
            ensure!(
                width > 1 && height > 1,
                "{path} has no picture that can be used",
                path = path.display()
            );
            frame = (frame.0.min(width), frame.1.min(height));
        }
        Ok((frame.0 & !1, frame.1 & !1))
    }

    /// Apply the colour/speed/geometry grade — everything except stitch
    /// normalization and stabilization — to a command in a fixed order. Shared
    /// by the single-command path and the per-clip stabilization path.
    fn apply_grade(
        &self,
        mut cmd: FFmpegCommand,
        has_audio: bool,
        target_fps: Option<&str>,
        profile_lut: Option<&Path>,
    ) -> FFmpegCommand {
        // Speed (resampled to the target fps so a speed-up drops frames).
        if self.speed_multiplier != 1.0 {
            if let Some(fps) = target_fps {
                log::info!(
                    "Resampling to {fps} fps after a {speed}x speed change",
                    speed = self.speed_multiplier
                );
            }
            cmd = cmd.speed(self.speed_multiplier, has_audio, target_fps);
        }

        // LUT (explicit, else from the colour profile). Run ffmpeg from the
        // LUT's directory and reference it by basename, so a path with
        // colons/backslashes/commas (Windows drives, odd dirs) isn't mis-parsed
        // as filtergraph syntax. Input/output paths are absolute, so changing
        // the working directory is safe.
        let lut = self.lut_file.as_deref().or(profile_lut);
        if let Some(lut) = lut {
            if self.lut_file.is_none() {
                log::info!(
                    "Applying {} profile LUT: {}",
                    self.color.input.label(),
                    lut.display()
                );
            }
            match (
                lut.parent().filter(|p| !p.as_os_str().is_empty()),
                lut.file_name(),
            ) {
                (Some(parent), Some(name)) => {
                    cmd = cmd.current_dir(absolutize(parent)).lut3d(name);
                }
                _ => cmd = cmd.lut3d(lut),
            }
        }

        // Dehaze (after the LUT, so it grades the Rec.709 image).
        if let Some(strength) = self.dehaze
            && strength > 0.0
        {
            log::info!("Applying dehaze (strength {strength})");
            cmd = cmd.dehaze(strength);
        }

        // Contrast / saturation.
        if self.contrast != 1.0 || self.saturation != 1.0 {
            cmd = cmd.color_enhance(self.contrast, self.saturation);
        }

        // Rotation: ffmpeg autorotates by default. `--no-auto-rotate` disables
        // that (`-noautorotate`) so footage keeps its stored orientation. We do
        // NOT also transpose — that double-rotated, because autorotation stayed
        // active.
        if !self.auto_rotate {
            cmd = cmd.disable_autorotate();
        }

        if let Some(strength) = self.denoise {
            cmd = cmd.denoise(strength);
        }
        if let Some(strength) = self.sharpen {
            cmd = cmd.sharpen(strength);
        }
        if let Some(vibrance) = self.vibrance {
            cmd = cmd.vibrance(vibrance);
        }
        if let Some(ref curves) = self.curves {
            cmd = cmd.curves(curves);
        }
        if let Some(hue_shift) = self.hue_shift {
            cmd = cmd.hue_shift(hue_shift);
        }
        let balance = self.color_balance.as_deref().and_then(parse_color_balance);
        if let Some([shadows, midtones, highlights]) = balance {
            cmd = cmd.color_balance(shadows.into(), midtones.into(), highlights.into());
        }
        if let Some(ref selective) = self.selective_color {
            cmd = cmd.selective_color(selective);
        }
        if let Some((width, height)) = self.scale.as_deref().and_then(parse_scale) {
            cmd = cmd.scale(width, height);
        }
        cmd
    }

    /// Fail now, and not when all clips are analyzed, if ffmpeg cannot write such a
    /// file with this encoder. The test file goes next to `output`.
    fn check_format(&self, probes: &[Probe], output: &Path) -> Result<()> {
        // Some encoders take only certain sizes and rates.
        let infos: Vec<_> = probes.iter().map(|clip| clip.info.clone()).collect();
        let common = self.common_dimensions(&infos)?;
        let (width, height) = match &infos[..] {
            [info] => target_dimensions(info, self.auto_rotate),
            _ => common,
        };
        let rate = self.target_fps(&probes[0]);
        let rate = rate.map_or_else(|| self.stitch_rate(&probes[0]), Ok)?;
        // As the clip itself, it can have odd sides until it is scaled.
        let black = format!("color=black:s={width}x{height}:r={rate},format=yuv444p");
        let mut command = tool("ffmpeg");
        command.args(["-v", "error", "-y", "-f", "lavfi", "-i", &black]);
        if let Some((width, height)) = self.scale.as_deref().and_then(parse_scale) {
            command.args(["-vf", &format!("scale={width}:{height}")]);
        }
        let codec = self.effective_codec();
        command.args(["-frames:v", "1", "-c:v", codec]);
        let format = FFmpegCommand::new("", "").video_codec(codec);
        command.args(["-pix_fmt", format.output_pixel_format()]);
        let mut file = output.with_file_name("test");
        if let Some(extension) = output.extension() {
            file.set_extension(extension);
        }
        let test = capture(command.arg(&file))?;
        let _ = std::fs::remove_file(&file);
        ensure!(
            test.status.success(),
            "Cannot write {output} with {codec}: {messages}",
            output = self.output_path.display(),
            messages = String::from_utf8_lossy(&test.stderr).trim()
        );
        Ok(())
    }

    /// Stabilize with two-pass `vidstab`. When stitching, each clip is graded
    /// and stabilized independently before concatenation, so smoothing never
    /// crosses a cut (no artificial pan at boundaries). Motion is detected on a
    /// brightness-normalized copy so exposure (EV) changes don't induce shake.
    /// The result is written to `output`, without sound.
    fn encode_stabilized(
        &self,
        probes: &[Probe],
        profile_lut: Option<&Path>,
        output: &Path,
        bar: &Bar,
    ) -> Result<StabilizedParts> {
        if self.hw_accel {
            log::warn!(
                "--hw-accel is not applied on the stabilization path; grade/detect/transform use the software codec"
            );
        }
        let mut params = VidstabParams::default();
        if let Some(smoothing) = self.stabilize_smoothing {
            params.smoothing = smoothing;
        }
        let target_fps = self.target_fps(&probes[0]);
        // Final-encode settings, mirrored so --quality/--bitrate/--threads
        // are honored.
        let enc = stabilize::EncodeOpts {
            codec: self.effective_codec(),
            rate: self.effective_rate()?,
            threads: self.threads,
        };

        let tmp = private_temp_dir("speedy-stab-", &std::env::temp_dir())?;

        let metadata = tmp.path().join("metadata.txt");
        std::fs::write(&metadata, &probes[0].metadata)?;

        // Stitched segments get a common size and frame rate, so the
        // stream-copy concat sees matching frames and time bases.
        let mut infos: Vec<_> = probes.iter().map(|clip| clip.info.clone()).collect();
        // Not when the picture is finished: a clip that is gone by then has not
        // lost its sound.
        let mut tracks = Vec::new();
        for ((path, info), clip) in self.inputs.iter().zip(&mut infos).zip(probes) {
            let count = if probes.len() > 1 { 1 } else { usize::MAX };
            tracks = check_sound(path, info, clip.sound_tracks.min(count))?;
        }
        let stitch = (infos.len() > 1).then(|| {
            anyhow::Ok((
                self.common_dimensions(&infos)?,
                self.stitch_rate(&probes[0])?,
            ))
        });
        let stitch = stitch.transpose()?;
        let mut segments = Vec::with_capacity(infos.len());
        let mut streams = Vec::with_capacity(infos.len());
        let total = infos.len();
        for (i, (clip, Probe { film, .. })) in self.inputs.iter().zip(probes).enumerate() {
            log::info!(
                "Clip {n}/{total}: grade + stabilize (two-pass vidstab, smoothing={smoothing})",
                n = i + 1,
                smoothing = params.smoothing
            );
            // Matroska intermediates accept every codec speedy supports (incl.
            // ProRes/VP9/AV1), unlike an `.mp4` intermediate.
            let graded = tmp.path().join(format!("graded_{i}.mkv"));
            let mut cmd = FFmpegCommand::new(absolutize(clip), &graded)
                .video_codec(enc.codec)
                .rate_control(intermediate_rate(&enc))
                .films(vec![film.clone()])
                .total_duration(total_length(&infos[i..=i]) / self.speed_multiplier)
                .video_only()
                .overwrite();
            if let Some(((width, height), fps)) = &stitch {
                cmd = cmd.scale_pad(*width, *height, fps);
            }
            if let Some(threads) = self.threads {
                cmd = cmd.threads(threads);
            }
            let cmd = self.apply_grade(cmd, false, target_fps.as_deref(), profile_lut);
            streams.push(cmd.picture_stream());
            let step = |name| bar.step(&format!("{n}/{total} {name}", n = i + 1));
            cmd.execute(step("grading"))?;
            let trf = tmp.path().join(format!("t_{i}.trf"));
            let progress = step("analyzing");
            stabilize::detect_with(&graded, &trf, &params, RETRY_ATTEMPTS, progress)?;
            let stabilized = match stitch {
                Some(_) => tmp.path().join(format!("stab_{i}.mkv")),
                None => output.to_path_buf(),
            };
            let progress = step("steadying");
            stabilize::transform_with(
                &graded,
                &stabilized,
                &trf,
                stitch.is_none().then_some(&metadata),
                &enc,
                &params,
                RETRY_ATTEMPTS,
                progress,
            )?;
            // They can be large, and the next clip needs room for its own.
            for used in [graded, trf] {
                if let Err(e) = std::fs::remove_file(&used) {
                    log::debug!("Could not remove {used}: {e}", used = used.display());
                }
            }
            segments.push(stabilized);
        }
        if stitch.is_some() {
            let total = total_length(&infos) / self.speed_multiplier;
            let progress = bar.step("Joining clips");
            stabilize::concat_with(&segments, output, Some(&metadata), total, progress)?;
        }
        Ok(StabilizedParts {
            infos,
            streams,
            segments,
            tracks,
            temp: tmp,
        })
    }

    /// Replace the finished `picture` with one that has the sound of the clips.
    /// It stays silent, with a warning, only if the sound is to blame. If a single
    /// clip has more tracks, it first gets a chance with one of them.
    fn add_stabilized_sound(
        &self,
        parts: StabilizedParts,
        picture: &Path,
        bar: &Bar,
    ) -> Result<()> {
        let StabilizedParts {
            mut infos,
            streams,
            segments,
            tracks,
            temp,
        } = parts;
        let silent = |reason: &str| {
            log::warn!("The video will be silent: {reason}");
            Ok(())
        };
        if !infos.iter().any(|clip| clip.has_audio) {
            return Ok(());
        }
        log::info!("Adding the sound");
        let progress = bar.step("Adding sound");
        let mut sounds = Vec::with_capacity(infos.len());
        let parts = self
            .inputs
            .iter()
            .zip(&mut infos)
            .zip(streams.iter().zip(&segments));
        for ((path, info), (stream, segment)) in parts {
            if info.has_audio {
                info.video_start = Some(start_of_picture(path, stream)?);
            }
            // As long as the join made it, so that no rounding adds up.
            let segment = get_video_info(segment)?;
            let duration = segment.video_duration.unwrap_or(segment.duration);
            let duration = duration * self.speed_multiplier;
            if duration <= 0.0 {
                return silent("the output format has no timing for sound to follow");
            }
            sounds.push(StitchAudio {
                track: 0,
                offset: info.has_audio.then(|| info.audio_offset()),
                duration,
            });
        }
        if let ([clip], [sound]) = (&infos[..], &sounds[..]) {
            let start = clip.video_start.unwrap_or(0.0);
            sounds = tracks
                .iter()
                .map(|&(track, sound_start)| StitchAudio {
                    track,
                    offset: Some(sound_start - start),
                    duration: sound.duration,
                })
                .collect();
        }
        // The picture is needed twice now. Make room for it.
        drop(temp);
        let mut with_sound = picture.with_file_name("sound");
        if let Some(extension) = picture.extension() {
            with_sound.set_extension(extension);
        }
        // FFmpeg moves the start of the picture to zero, but WMV does not tell it
        // where that is.
        let delay = match get_video_info(picture)?.video_start {
            Some(_) => 0.0,
            None => start_of_picture(picture, &map_film("v"))?,
        };
        let mut sound = AddedSound {
            picture,
            // The sound of a single clip may be longer than its picture.
            length: match &infos[..] {
                [clip] => clip.duration,
                _ => sounds.iter().map(|sound| sound.duration).sum(),
            },
            clips: self.inputs.iter().map(PathBuf::as_path).collect(),
            sounds,
            speed: self.speed_multiplier,
            delay,
        };
        loop {
            let reason = match sound.add(&with_sound, progress.clone()) {
                Ok(()) if count_packets(&with_sound)? == count_packets(picture)? => {
                    std::fs::rename(&with_sound, picture)?;
                    return Ok(());
                }
                // Some formats end the picture with the sound.
                Ok(()) => "with sound, the picture did not stay complete".to_string(),
                Err(e) => {
                    let _ = std::fs::remove_file(&with_sound);
                    ensure_not_interrupted()?;
                    if !sound.is_to_blame(&e, &with_sound) {
                        return Err(e);
                    }
                    format!("{e:#}")
                }
            };
            let _ = std::fs::remove_file(&with_sound);
            let count = sound.sounds.len();
            if self.inputs.len() > 1 || count < 2 {
                return silent(&reason);
            }
            let track = sound.sounds[0].track + 1;
            log::warn!("Only sound track {track} is kept, not all {count}: {reason}");
            sound.sounds.truncate(1);
        }
    }
}

/// Have the system write a finished video to the disk itself. Else a loss of power
/// soon after could leave an empty file in the place of the old output.
fn store(finished: &Path) -> Result<()> {
    // Windows wants the right to write for this.
    let file = OpenOptions::new().write(true).open(finished);
    match file.and_then(|file| file.sync_all()) {
        Err(e) if !cannot_sync(&e) => {
            Err(e).context("The system could not write the finished video to the disk")
        }
        _ => Ok(()),
    }
}

/// Whether `error` says that the file system has no such function. Some network
/// and user space ones do not.
fn cannot_sync(error: &std::io::Error) -> bool {
    #[cfg(unix)]
    {
        use libc::{EINVAL, ENOSYS, ENOTSUP, ENOTTY, EOPNOTSUPP};
        // The last two are the same on Linux, but not on macOS.
        let codes = [EINVAL, ENOSYS, ENOTTY, ENOTSUP, EOPNOTSUPP];
        error
            .raw_os_error()
            .is_some_and(|code| codes.contains(&code))
    }
    #[cfg(not(unix))]
    matches!(
        error.kind(),
        ErrorKind::Unsupported | ErrorKind::InvalidInput
    )
}

fn start_of_picture(path: &Path, stream: &[String]) -> Result<f64> {
    first_picture(path, stream)
        .with_context(|| format!("Cannot use the picture of {path}", path = path.display()))
}

/// Find out which of the first `count` sound tracks of a clip can be used, and when
/// each starts. The others are left out, with a warning.
fn check_sound(path: &Path, info: &mut VideoInfo, count: usize) -> Result<Vec<(usize, f64)>> {
    let mut usable = Vec::new();
    for track in 0..count {
        match first_sound(path, track) {
            Ok(start) => usable.push((track, start)),
            Err(e) => {
                ensure_not_interrupted()?;
                let path = path.display();
                if is_no_verdict(&e) {
                    return Err(e.context(format!("Could not check the sound of {path}")));
                }
                if count == 1 {
                    log::warn!("Cannot use the sound of {path}, which will be silent: {e:#}");
                } else {
                    log::warn!(
                        "Cannot use sound track {number} of {path}, which is left out: {e:#}",
                        number = track + 1
                    );
                }
            }
        }
    }
    info.has_audio = !usable.is_empty();
    if let Some(&(_, start)) = usable.first() {
        info.audio_start = Some(start);
    }
    Ok(usable)
}

/// Number of attempts for each stabilization ffmpeg pass before giving up.
/// `vidstab`/encoder crashes can be intermittent, leaving a truncated file; we
/// retry until the pass validates rather than trusting one exit code.
const RETRY_ATTEMPTS: u32 = 6;

/// The length of the pictures of all clips, or 0 if that of one is unknown.
fn total_length(infos: &[VideoInfo]) -> f64 {
    let lengths = infos.iter().map(|i| i.video_duration.unwrap_or(i.duration));
    if lengths.clone().all(|length| length > 0.0) {
        lengths.sum()
    } else {
        0.0
    }
}

/// The rate control of the graded clip that is then stabilized: high quality, so
/// that the extra encode does not visibly degrade the grade. An encoder without
/// a CRF gets the bitrate that was asked for.
fn intermediate_rate(enc: &stabilize::EncodeOpts) -> Option<RateControl> {
    let crf = match enc.rate {
        Some(RateControl::Crf(crf)) => crf.min(16),
        _ => 16,
    };
    Some(RateControl::Crf(crf))
        .filter(|rate| rate.suits(enc.codec))
        .or(enc.rate)
}

/// Write a compiled-in LUT to a private temp dir: ffmpeg's `lut3d` reads a file.
fn write_lut(name: &str, content: &str) -> Result<ProfileLut> {
    let dir = private_temp_dir("speedy-lut-", &std::env::temp_dir())?;
    let path = dir.path().join(name);
    std::fs::write(&path, content)?;
    Ok(ProfileLut {
        path,
        _temp: Some(dir),
    })
}

/// Freshly created with a random name, so no other user can plant links in it,
/// and closed to them. Removed on drop.
fn private_temp_dir(prefix: &str, parent: &Path) -> Result<TempDir> {
    let mut builder = tempfile::Builder::new();
    builder.prefix(prefix);
    #[cfg(unix)]
    builder.permissions(std::os::unix::fs::PermissionsExt::from_mode(0o700));
    builder.tempdir_in(parent).with_context(|| {
        format!(
            "Failed to create a temp dir in {parent}",
            parent = parent.display()
        )
    })
}

/// Let the same accounts use `new` as the file `old_path` that it is about to
/// replace, or only its owner if that is not possible: never more accounts.
/// `new` still has to be out of reach of others.
fn copy_access(old_path: &Path, old: &Metadata, new: &Path) -> std::io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::{MetadataExt, PermissionsExt, chown};
        // Some mounts show every file with one mode and owner, and refuse this.
        let set_mode = |mode: u32| {
            if std::fs::metadata(new)?.mode() & 0o777 == mode {
                return Ok(());
            }
            std::fs::set_permissions(new, PermissionsExt::from_mode(mode))
        };
        let output = old_path.display();
        let ours = std::fs::metadata(new)?;
        // Only root may give files away.
        if ours.uid() != old.uid() && chown(new, Some(old.uid()), None).is_err() {
            log::warn!("{output} belonged to another user; the new one belongs to you");
        }
        let mode = old.mode() & 0o777;
        let same_group = ours.gid() == old.gid() || chown(new, None, Some(old.gid())).is_ok();
        let copied = same_group
            && set_mode(mode).is_ok()
            && copy_acl(old_path, new).is_ok()
            // If it was closed to someone since `old` was read, do not open it.
            && std::fs::symlink_metadata(old_path)
                .is_ok_and(|now| (now.mode(), now.gid()) == (old.mode(), old.gid()));
        if !copied {
            log::warn!(
                "Could not give the new {output} the access rights of the old one; only its owner can open it"
            );
            remove_acl(new)?;
            set_mode(mode & 0o700)?;
        }
        Ok(())
    }
    #[cfg(not(unix))]
    {
        let _ = old_path;
        std::fs::set_permissions(new, old.permissions())
    }
}

/// The access control list of a file, where Linux keeps it.
#[cfg(target_os = "linux")]
const ACL: &str = "system.posix_acl_access";

/// Give `new` the access control list of `old`, or none if that has none: it may
/// have got one from the defaults of its directory.
#[cfg(target_os = "linux")]
fn copy_acl(old: &Path, new: &Path) -> std::io::Result<()> {
    use rustix::{fs, io::Errno};
    // The most that Linux allows.
    let mut acl = vec![0; 65536];
    match fs::getxattr(old, ACL, &mut acl[..]) {
        Ok(length) => Ok(fs::setxattr(
            new,
            ACL,
            &acl[..length],
            fs::XattrFlags::empty(),
        )?),
        Err(Errno::NODATA | Errno::OPNOTSUPP) => remove_acl(new),
        Err(e) => Err(e.into()),
    }
}

#[cfg(target_os = "linux")]
fn remove_acl(path: &Path) -> std::io::Result<()> {
    use rustix::{fs, io::Errno};
    // Look first: a mount may refuse any change, even one that changes nothing.
    match fs::getxattr_query(path, ACL) {
        Ok(_) => Ok(fs::removexattr(path, ACL)?),
        Err(Errno::NODATA | Errno::OPNOTSUPP) => Ok(()),
        Err(e) => Err(e.into()),
    }
}

/// Not implemented for the lists of other systems.
#[cfg(all(unix, not(target_os = "linux")))]
fn copy_acl(_old: &Path, _new: &Path) -> std::io::Result<()> {
    Ok(())
}

#[cfg(all(unix, not(target_os = "linux")))]
fn remove_acl(_path: &Path) -> std::io::Result<()> {
    Ok(())
}

/// Whether ffmpeg reads `options` as those of one filter: with nothing outside of
/// quotes that ends it, and no quote left open. What they say is for ffmpeg to check.
fn is_one_filter(options: &str) -> bool {
    let mut quoted = false;
    let mut chars = options.chars();
    while let Some(c) = chars.next() {
        match c {
            '\'' => quoted = !quoted,
            '\\' if !quoted && chars.next().is_none() => return false,
            ',' | ';' | '[' | ']' if !quoted => return false,
            _ => {}
        }
    }
    !quoted
}

/// Check a `--selective-color` spec: comma-separated `range=c:m:y:k` entries,
/// each value from -1 to 1.
fn validate_selective_color(spec: &str) -> Result<()> {
    const RANGES: [&str; 9] = [
        "reds", "yellows", "greens", "cyans", "blues", "magentas", "whites", "neutrals", "blacks",
    ];
    let valid = spec.split(',').all(|entry| {
        entry.split_once('=').is_some_and(|(range, values)| {
            let in_bounds = |v: &str| v.parse().is_ok_and(|v: f32| (-1.0..=1.0).contains(&v));
            RANGES.contains(&range)
                && values.split(':').count() == 4
                && values.split(':').all(in_bounds)
        })
    });
    ensure!(
        valid,
        "Invalid --selective-color {spec:?}; expected e.g. \"reds=0.1:0:-0.1:0,blues=-0.1:0:0.1:0\" (cyan:magenta:yellow:black, -1 to 1) with ranges {ranges}",
        ranges = RANGES.join(", ")
    );
    Ok(())
}

/// Parse `"rs:gs:bs,rm:gm:bm,rh:gh:bh"`: shadows, midtones and highlights, each
/// value from -1 to 1.
fn parse_color_balance(spec: &str) -> Option<[[f32; 3]; 3]> {
    let triple = |part: &str| -> Option<[f32; 3]> {
        let values: Option<Vec<f32>> = part
            .split(':')
            .map(|v| v.trim().parse().ok().filter(|v| (-1.0..=1.0).contains(v)))
            .collect();
        values?.try_into().ok()
    };
    let triples: Option<Vec<_>> = spec.split(',').map(triple).collect();
    triples?.try_into().ok()
}

/// Parse a `--scale` spec (`"WxH"` or `"W:H"`; `-1` = auto height). Returns
/// `None` for malformed input, which [`VideoProcessor::validate`] refuses.
fn parse_scale(spec: &str) -> Option<(i32, i32)> {
    let (w, h) = spec.split_once('x').or_else(|| spec.split_once(':'))?;
    let width: i32 = w.trim().parse().ok()?;
    // -1 (auto) is valid and parses fine; a non-numeric height is malformed.
    let height: i32 = h.trim().parse().ok()?;
    Some((width, height))
}

/// Display dimensions of a clip, accounting for a 90°/270° rotation flag
/// (cameras often store rotated footage with a rotation tag).
fn display_dimensions(info: &crate::VideoInfo) -> (u32, u32) {
    if info.rotation.abs() % 180 == 90 {
        (info.height, info.width)
    } else {
        (info.width, info.height)
    }
}

/// The frame size the scale/pad target should match for stitching. With
/// autorotation on (default), filters see the rotated display frame, so use
/// display dimensions. With `--no-auto-rotate`, ffmpeg keeps the stored frame,
/// so use the stored dimensions — otherwise a rotated clip is scaled/padded into
/// a swapped canvas and comes out sideways and letterboxed.
fn target_dimensions(info: &crate::VideoInfo, auto_rotate: bool) -> (u32, u32) {
    if auto_rotate {
        display_dimensions(info)
    } else {
        (info.width, info.height)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::VideoInfo;

    /// One entry more than the mode can say: user 1 may not read the file, which
    /// all others may.
    #[cfg(target_os = "linux")]
    #[test]
    fn a_replacement_opens_to_nobody_new() -> Result<()> {
        use rustix::{fs, io::Errno};
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir()?;
        let (old, new) = (dir.path().join("old"), dir.path().join("new"));
        let mut acl = 2u32.to_le_bytes().to_vec();
        for (tag, rights, id) in [
            (0x01u16, 6u16, u32::MAX),
            (0x02, 0, 1),
            (0x04, 4, u32::MAX),
            (0x10, 4, u32::MAX),
            (0x20, 4, u32::MAX),
        ] {
            acl.extend(tag.to_le_bytes());
            acl.extend(rights.to_le_bytes());
            acl.extend(id.to_le_bytes());
        }
        let read = |path: &Path| {
            let mut found = vec![0; 256];
            let length = fs::getxattr(path, ACL, &mut found[..])?;
            found.truncate(length);
            Ok::<_, Errno>(found)
        };
        std::fs::write(&old, "")?;
        std::fs::write(&new, "")?;
        if let Err(Errno::OPNOTSUPP) = fs::setxattr(&old, ACL, &acl, fs::XattrFlags::empty()) {
            eprintln!("skipped: no access lists on this file system");
            return Ok(());
        }
        copy_access(&old, &old.metadata()?, &new)?;
        assert_eq!(read(&new)?, acl);
        assert_eq!(new.metadata()?.permissions().mode() & 0o777, 0o644);

        // Closed since `stale` was read: only the owner may open the new one.
        std::fs::remove_file(&new)?;
        std::fs::write(&new, "")?;
        let stale = old.metadata()?;
        let mut closed = acl.clone();
        for rights in [22, 30, 38] {
            closed[rights] = 0;
        }
        closed[14] = 4;
        fs::setxattr(&old, ACL, &closed, fs::XattrFlags::empty())?;
        copy_access(&old, &stale, &new)?;
        assert_eq!(read(&new), Err(Errno::NODATA));
        assert_eq!(new.metadata()?.permissions().mode() & 0o777, 0o600);
        // The same without a list.
        fs::removexattr(&old, ACL)?;
        std::fs::set_permissions(&old, PermissionsExt::from_mode(0o600))?;
        copy_access(&old, &stale, &new)?;
        assert_eq!(new.metadata()?.permissions().mode() & 0o777, 0o600);

        // One that the new file got from its directory goes.
        fs::setxattr(&new, ACL, &acl, fs::XattrFlags::empty())?;
        std::fs::set_permissions(&old, PermissionsExt::from_mode(0o640))?;
        copy_access(&old, &old.metadata()?, &new)?;
        assert_eq!(read(&new), Err(Errno::NODATA));
        assert_eq!(new.metadata()?.permissions().mode() & 0o777, 0o640);
        Ok(())
    }

    fn info(width: u32, height: u32, rotation: i32) -> VideoInfo {
        VideoInfo {
            duration: 0.0,
            width,
            height,
            fps: 30.0,
            rotation,
            has_audio: false,
            video_start: None,
            video_duration: None,
            audio_start: None,
            audio_duration: None,
            color_space: None,
            color_range: None,
        }
    }

    fn clip() -> Probe {
        Probe {
            is_hevc: false,
            ends: Vec::new(),
            metadata: String::new(),
            info: info(3840, 2160, 0),
            film: "0".to_string(),
            base_rate: Some("60/1".to_string()),
            average_rate: None,
            sound_tracks: 0,
            is_simple: true,
        }
    }

    #[test]
    fn display_dimensions_swap_on_quarter_turns_only() {
        // Upright / half-turn: dimensions stay as stored.
        assert_eq!(display_dimensions(&info(3840, 2160, 0)), (3840, 2160));
        assert_eq!(display_dimensions(&info(3840, 2160, 180)), (3840, 2160));
        // Quarter turns (camera stored the frame rotated): width/height swap.
        assert_eq!(display_dimensions(&info(3384, 6016, -90)), (6016, 3384));
        assert_eq!(display_dimensions(&info(3384, 6016, 90)), (6016, 3384));
        assert_eq!(display_dimensions(&info(3384, 6016, 270)), (6016, 3384));
    }

    #[test]
    fn missing_profile_lut_degrades_to_none() {
        // No S-Log LUT is shipped or compiled in, so the profile must skip
        // color conversion (None) rather than abort.
        let lut = PathBuf::from("luts/sony_slog_to_rec709.cube");
        if lut.exists() {
            // Skip when a developer happens to have the LUT present locally.
            return;
        }
        let processor =
            VideoProcessor::new("in.mp4", "out.mp4").input_color(crate::InputColor::SLog);
        assert!(processor.get_profile_lut().unwrap().is_none());
    }

    #[test]
    fn rate_value_parses_rational_and_decimal() {
        assert_eq!(rate_value("30000/1001"), Some(30000.0 / 1001.0));
        assert_eq!(rate_value("30"), Some(30.0));
        assert_eq!(rate_value("60.0"), Some(60.0));
        // Degenerate or malformed rates are rejected so they never reach `fps=`.
        assert_eq!(rate_value("0/0"), None);
        assert_eq!(rate_value("0"), None);
        assert_eq!(rate_value("abc"), None);
    }

    #[test]
    fn dehaze_builder_sets_strength() {
        let processor = VideoProcessor::new("in.mp4", "out.mp4").dehaze(0.5);
        assert_eq!(processor.dehaze, Some(0.5));
        // Off by default.
        assert_eq!(VideoProcessor::new("in.mp4", "out.mp4").dehaze, None);
    }

    #[test]
    fn output_fps_builder_sets_target() {
        let processor = VideoProcessor::new("in.mp4", "out.mp4").output_fps("60");
        assert_eq!(processor.output_fps.as_deref(), Some("60"));
        // Unset by default, so the source fps is used.
        let default = VideoProcessor::new("in.mp4", "out.mp4");
        assert_eq!(default.output_fps, None);
    }

    #[test]
    fn stabilize_smoothing_builder_sets_field() {
        let p = VideoProcessor::new("in.mp4", "out.mp4").stabilize_smoothing(40);
        assert_eq!(p.stabilize_smoothing, Some(40));
        assert_eq!(
            VideoProcessor::new("in.mp4", "out.mp4").stabilize_smoothing,
            None
        );
    }

    #[test]
    fn target_fps_is_none_when_speed_unchanged() {
        // Default speed is 1.0, so there is no decimation target.
        let p = VideoProcessor::new("in.mp4", "out.mp4");
        assert_eq!(p.target_fps(&clip()), None);
    }

    #[test]
    fn values_without_effect_or_out_of_range_are_refused() {
        type Set = fn(VideoProcessor) -> VideoProcessor;
        let cases: [(&str, Set, Set); 14] = [
            ("speed", |p| p.speed(0.001), |p| p.speed(0.000_9)),
            ("speed", |p| p.speed(100_000.0), |p| p.speed(f64::INFINITY)),
            (
                "--stabilize-smoothing",
                |p| p.stabilize_smoothing(1000),
                |p| p.stabilize_smoothing(1001),
            ),
            (
                "--curves",
                |p| p.curves("b='0/0 0.5/0.58 1/1':r='0/0 1/1'"),
                |p| p.curves("preset=lighter,hflip"),
            ),
            (
                "--curves",
                |p| p.curves("lighter"),
                |p| p.curves("r='0/0 1/1"),
            ),
            (
                "--output-fps",
                |p| p.speed(2.0).output_fps("30000/1001"),
                |p| p.output_fps("30"),
            ),
            (
                "--output-fps",
                |p| p.speed(2.0).output_fps("30"),
                |p| p.speed(2.0).output_fps("inf"),
            ),
            (
                "--output-fps",
                |p| p.speed(2.0).output_fps("30"),
                |p| p.speed(2.0).output_fps("1/inf"),
            ),
            ("--contrast", |p| p.contrast(2.0), |p| p.contrast(f32::NAN)),
            ("--denoise", |p| p.denoise(10), |p| p.denoise(0)),
            ("--sharpen", |p| p.sharpen(0.1), |p| p.sharpen(2.1)),
            (
                "--hue-shift",
                |p| p.hue_shift(-180.0),
                |p| p.hue_shift(181.0),
            ),
            ("--quality", |p| p.quality(51), |p| p.quality(52)),
            (
                "--quality",
                |p| p.codec("vp9").quality(63),
                |p| p.codec("vp9").quality(64),
            ),
        ];
        for (flag, good, bad) in cases {
            let check = |set: Set| set(VideoProcessor::new("in.mp4", "out.mp4")).validate();
            assert!(check(good).is_ok(), "{flag}: {:?}", check(good));
            let error = check(bad).expect_err(flag).to_string();
            assert!(error.contains(flag), "{flag}: {error}");
        }
    }

    #[test]
    fn stitch_rate_is_the_real_one() {
        let processor = VideoProcessor::new("in.mp4", "out.mp4");
        for (base, average, expected) in [
            // A variable rate, whose base rate is only its finest time step.
            (Some("1000/1"), Some("30/1"), "30/1"),
            // One that a camera can have. Not every format takes any average.
            (Some("25/1"), Some("250/19"), "25/1"),
            // A constant rate, whose average is off by the length of the clip.
            (Some("60000/1001"), Some("59950/1001"), "60000/1001"),
            (Some("60/1"), None, "60/1"),
            (None, Some("30/1"), "30/1"),
            (None, None, "unknown"),
        ] {
            let clip = Probe {
                base_rate: base.map(str::to_string),
                average_rate: average.map(str::to_string),
                ..clip()
            };
            let rate = processor.stitch_rate(&clip);
            let rate = rate.unwrap_or("unknown".to_string());
            assert_eq!(rate, expected, "{base:?}, {average:?}");
        }
    }

    #[test]
    fn intermediate_rate_falls_back_to_the_requested_bitrate() {
        use RateControl::{Bitrate, Crf};
        for (codec, rate, expected) in [
            ("mpeg4", Some(Bitrate(20)), Some(Bitrate(20))),
            ("h264_nvenc", Some(Bitrate(20)), Some(Bitrate(20))),
            ("libx264", Some(Bitrate(20)), Some(Crf(16))),
            ("libx264", Some(Crf(23)), Some(Crf(16))),
            ("prores_ks", None, None),
        ] {
            let enc = stabilize::EncodeOpts {
                codec,
                rate,
                threads: None,
            };
            assert_eq!(intermediate_rate(&enc), expected, "{codec}, {rate:?}");
        }
    }

    #[test]
    fn apply_grade_orders_lut_before_dehaze() {
        // The dehaze must grade the Rec.709 image, i.e. run after the LUT.
        let p = VideoProcessor::new("in.mp4", "out.mp4")
            .lut("grade.cube")
            .dehaze(0.5);
        let built = p
            .apply_grade(
                crate::FFmpegCommand::new("in.mp4", "out.mp4"),
                false,
                None,
                None,
            )
            .build();
        let args: Vec<String> = built
            .get_args()
            .map(|a| a.to_string_lossy().into_owned())
            .collect();
        let idx = args
            .iter()
            .position(|a| a == "-filter_complex")
            .expect("expected -filter_complex");
        let fc = &args[idx + 1];
        let lut_at = fc.find("lut3d=file='grade.cube'").expect("lut present");
        let dehaze_at = fc.find("curves=all=").expect("dehaze present");
        assert!(lut_at < dehaze_at, "lut must precede dehaze: {fc}");
    }

    #[test]
    fn target_dimensions_uses_stored_dims_when_autorotate_off() {
        // -90 clip: stored portrait 3384x6016, displays landscape 6016x3384.
        let rotated = info(3384, 6016, -90);
        assert_eq!(target_dimensions(&rotated, true), (6016, 3384)); // display
        assert_eq!(target_dimensions(&rotated, false), (3384, 6016)); // stored
        // Unrotated clip is identical either way.
        let upright = info(3840, 2160, 0);
        assert_eq!(target_dimensions(&upright, true), (3840, 2160));
        assert_eq!(target_dimensions(&upright, false), (3840, 2160));
    }

    #[test]
    fn stitched_clips_get_an_even_frame_and_need_a_picture() -> Result<()> {
        let plan = |clip: VideoInfo| {
            VideoProcessor::new_multi(vec!["a.mp4".into(), "b.mp4".into()], "out.mp4")
                .plan(&probed(vec![info(161, 91, 0), clip]))
        };
        let graph = graph_of(&plan(info(163, 95, 0))?);
        assert!(graph.contains("pad=160:90:"), "{graph}");
        let error = plan(info(0, 0, 0)).expect_err("no picture").to_string();
        assert!(error.contains("b.mp4"), "{error}");
        Ok(())
    }

    #[test]
    fn parse_scale_parses_and_rejects() {
        assert_eq!(parse_scale("1920x1080"), Some((1920, 1080)));
        assert_eq!(parse_scale("1920:-1"), Some((1920, -1)));
        assert_eq!(parse_scale("1280x-1"), Some((1280, -1)));
        // No separator, or a non-numeric width/height: malformed.
        assert_eq!(parse_scale("1920"), None);
        assert_eq!(parse_scale("axb"), None);
        assert_eq!(parse_scale("1920xabc"), None);
    }

    #[test]
    fn absolutize_makes_relative_paths_absolute() {
        // A relative path becomes absolute (joined with cwd); cross-platform.
        assert!(absolutize(Path::new("rel/x.mp4")).is_absolute());
    }

    fn graph_of(cmd: &crate::FFmpegCommand) -> String {
        let built = cmd.build();
        let args: Vec<String> = built
            .get_args()
            .map(|a| a.to_string_lossy().into_owned())
            .collect();
        let idx = args
            .iter()
            .position(|a| a == "-filter_complex")
            .expect("expected -filter_complex");
        args[idx + 1].clone()
    }

    fn probed(infos: Vec<VideoInfo>) -> ProbedInputs {
        ProbedInputs {
            infos,
            stitch_fps: "30/1".to_string(),
            target_fps: Some("30/1".to_string()),
            profile_lut: None,
        }
    }

    #[test]
    fn plan_rejects_invalid_speed() {
        // Without the check, an input with audio spins forever in the atempo
        // chaining loop.
        let with_audio = VideoInfo {
            has_audio: true,
            ..info(1920, 1080, 0)
        };
        for bad in [0.0, -1.0, f64::NAN] {
            let result = VideoProcessor::new("in.mp4", "out.mp4")
                .speed(bad)
                .plan(&probed(vec![with_audio.clone()]));
            assert!(result.is_err(), "speed {bad} should be rejected by plan");
        }
    }

    #[test]
    fn malformed_color_balance_is_still_refused_with_hdr_output() {
        let hdr = |balance: &str| {
            VideoProcessor::new("in.mp4", "out.mp4")
                .input_color(crate::InputColor::DjiDLogDGamut)
                .output_color(crate::OutputColor::Rec2100Hlg)
                .color_balance_str(balance)
                .validate()
        };
        for balance in ["oops", "0.1:0:0,0:0:0,0:0:0.1"] {
            let error = hdr(balance).expect_err("HDR must refuse --color-balance");
            assert!(
                error
                    .to_string()
                    .contains("--color-balance is not available with HDR output"),
                "{balance}: {error}"
            );
        }
    }

    #[test]
    fn malformed_color_balance_and_scale_are_refused() {
        let new = || VideoProcessor::new("in.mp4", "out.mp4");
        for (balance, valid) in [
            ("-0.05:0.05:0.1,0:0:-0.05,0.05:-0.05:-0.1", true),
            ("oops", false),
            // Not to be read as 0.1:0.2:0.3.
            ("0.1:oops:0.2:0.3,0:0:0,0:0:0", false),
            ("0:0:0,0:0:0", false),
            ("2:0:0,0:0:0,0:0:0", false),
            ("NaN:0:0,0:0:0,0:0:0", false),
        ] {
            let result = new().color_balance_str(balance).validate();
            assert_eq!(result.is_ok(), valid, "{balance}: {result:?}");
        }
        let hdr = || {
            new()
                .input_color(crate::InputColor::DjiDLogDGamut)
                .output_color(crate::OutputColor::Rec2100Hlg)
        };
        for (route, processor) in [("Rec.709", new()), ("HDR", hdr())] {
            let result = processor.scale("1920").validate();
            assert!(result.is_err(), "{route}");
        }
    }

    #[test]
    fn hdr_stitch_pins_every_input_to_the_resolved_matrix_and_10_bit() -> Result<()> {
        // An untagged clip resolves to BT.709 limited, the same as the tagged
        // one, so both must be read that way and neither narrowed to 8 bits.
        let tagged = VideoInfo {
            color_space: Some("bt709".to_string()),
            color_range: Some("tv".to_string()),
            ..info(1920, 1080, 0)
        };
        let hdr = |inputs: Vec<PathBuf>| {
            VideoProcessor::new_multi(inputs, "out.mp4")
                .input_color(crate::InputColor::DjiDLogDGamut)
                .output_color(crate::OutputColor::Rec2100Hlg)
        };
        let two = || vec![PathBuf::from("a.mp4"), PathBuf::from("b.mp4")];
        let pin = "force_original_aspect_ratio=decrease:in_color_matrix=bt709:out_color_matrix=bt709:in_range=limited:out_range=limited,format=yuv420p10le|yuv422p10le|yuv444p10le,pad=";
        for infos in [
            vec![info(1920, 1080, 0), tagged.clone()],
            vec![tagged.clone(), tagged.clone()],
            vec![info(1920, 1080, 0), info(1920, 1080, 0)],
        ] {
            let graph = graph_of(&hdr(two()).plan(&probed(infos))?);
            assert_eq!(graph.matches(pin).count(), 2, "{graph}");
        }

        // Clips that resolve to different matrices are still refused.
        let bt2020 = VideoInfo {
            color_space: Some("bt2020nc".to_string()),
            ..tagged.clone()
        };
        assert!(
            hdr(two())
                .plan(&probed(vec![tagged.clone(), bt2020]))
                .is_err()
        );

        // A single HDR clip and a Rec.709 stitch carry no pin.
        let single =
            graph_of(&hdr(vec![PathBuf::from("a.mp4")]).plan(&probed(vec![tagged.clone()]))?);
        assert!(!single.contains("in_color_matrix"), "{single}");
        let sdr = VideoProcessor::new_multi(two(), "out.mp4")
            .plan(&probed(vec![info(1920, 1080, 0), tagged]))?;
        assert_eq!(
            graph_of(&sdr),
            "[0:v]scale=1920:1080:force_original_aspect_ratio=decrease,pad=1920:1080:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=30/1,setpts=PTS-STARTPTS[v0];\
             [1:v]scale=1920:1080:force_original_aspect_ratio=decrease,pad=1920:1080:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=30/1,setpts=PTS-STARTPTS[v1];\
             [v0][v1]concat=n=2:v=1[cat];[cat]format=yuv420p[v]"
        );
        Ok(())
    }

    #[test]
    fn process_rejects_empty_inputs() {
        // A library caller can build an empty processor; it must return an
        // error rather than panicking on input indexing.
        let result = VideoProcessor::new_multi(Vec::new(), "out.mp4").process();
        assert!(result.is_err(), "empty inputs should error, not panic");
    }
}
