use anyhow::{Context, Result, anyhow, ensure};
use serde_json::Value;
use std::collections::VecDeque;
use std::ffi::OsString;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitStatus, Output, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, LazyLock, OnceLock, mpsc};
use std::thread::{self, JoinHandle};
use std::time::Duration;

use crate::color::filter_quote;

static INTERRUPTED: LazyLock<Arc<AtomicBool>> = LazyLock::new(Arc::default);

/// Set this flag, for example from a signal handler, to stop the FFmpeg that is
/// running and make the current and any later run fail after removing its
/// temporary files.
pub fn interrupt_flag() -> Arc<AtomicBool> {
    INTERRUPTED.clone()
}

pub(crate) fn ensure_not_interrupted() -> Result<()> {
    ensure!(!INTERRUPTED.load(Ordering::SeqCst), "Interrupted");
    Ok(())
}

/// `ffmpeg` or `ffprobe`, cut off from our standard input. While it encodes,
/// FFmpeg reads one-letter commands from there, terminal or not, and a `q` ends
/// the output early with exit status 0.
pub(crate) fn tool(program: &str) -> Command {
    let mut command = Command::new(program);
    command.stdin(Stdio::null());
    // Its messages are read, and colors would hide them.
    command.env_remove("AV_LOG_FORCE_COLOR");
    command
}

/// Like [`Command::output`], but also ended by [`interrupt_flag`], and with no
/// more than [`Messages`] keeps of standard error.
pub(crate) fn capture(command: &mut Command) -> Result<Output> {
    ensure_not_interrupted()?;
    command.stdout(Stdio::piped()).stderr(Stdio::piped());
    let mut child = Running(command.spawn()?);
    let stdout = child.0.stdout.take().context("No standard output")?;
    let stderr = child.0.stderr.take().context("No standard error")?;
    let stdout = thread::spawn(move || {
        let mut bytes = Vec::new();
        BufReader::new(stdout).read_to_end(&mut bytes)?;
        Ok(bytes)
    });
    let stderr = read_messages(stderr, |_| {});
    let status = child.wait();
    let (stdout, stderr) = (joined(stdout), joined(stderr));
    Ok(Output {
        status: status?,
        stdout: stdout?,
        stderr: stderr?,
    })
}

/// Has FFmpeg tell its progress on standard output, for [`follow`], and not in
/// its messages.
pub(crate) const PROGRESS: [&str; 3] = ["-nostats", "-progress", "pipe:1"];

/// Makes it an error if nothing at all is left to write.
const NOT_EMPTY: [&str; 2] = ["-abort_on", "empty_output"];

/// What the callback of [`follow`] is worked out from.
enum Event {
    /// The length of an input, in seconds. NaN if it is unknown.
    Input(f64),
    /// How far the output is, in seconds.
    Output(f64),
    Success,
}

/// The length of an output, on which its percentages count.
#[derive(Clone, Copy)]
pub(crate) enum Length {
    /// In seconds. 0 if it is unknown.
    Seconds(f64),
    /// That of the first `count` inputs together, played `speed` times as fast.
    Inputs { count: usize, speed: f64 },
}

/// Run an FFmpeg with the [`PROGRESS`] options to its end, or until
/// [`interrupt_flag`] is set. For the callback see [`FFmpegCommand::execute`].
pub(crate) fn follow(
    command: &mut Command,
    length: Length,
    callback: impl Fn(f64, String) + Send + 'static,
) -> Result<()> {
    ensure_not_interrupted()?;
    command.stdout(Stdio::piped()).stderr(Stdio::piped());
    let mut child = Running(command.spawn().context("Failed to spawn FFmpeg process")?);
    let stdout = child.0.stdout.take().context("No standard output")?;
    let stderr = child.0.stderr.take().context("No standard error")?;
    let args: Vec<_> = command.get_args().collect();
    let names = args.windows(2).filter(|pair| pair[0] == "-i");
    let names: Vec<_> = names.map(|pair| pair[1].to_owned()).collect();

    // Sending fails only once the callback has panicked, which stops nothing.
    let (events, received) = mpsc::channel();
    let inputs = events.clone();
    let mut expected = match length {
        Length::Seconds(_) => 0,
        Length::Inputs { count, .. } => count,
    };
    let incomplete = Arc::new(OnceLock::new());
    let noted = incomplete.clone();
    let messages = read_messages(stderr, move |line| {
        // Older ones, such as 5.1, can end with 0 all the same if the disk is full.
        // All of them do if an input cannot be read to its end.
        if line.starts_with(b"Error writing trailer of ")
            || line.starts_with(b"Error closing file ")
            || is_read_error(line, &names)
        {
            let _ = noted.set(String::from_utf8_lossy(line).trim_end().to_string());
        }
        if expected > 0
            && let Some(length) = input_length(line)
        {
            expected -= 1;
            let _ = inputs.send(Event::Input(length));
        }
    });
    let outputs = events.clone();
    let progress = thread::spawn(move || {
        read_lines(stdout, |line| {
            if let Some(time) = output_time(line) {
                let _ = outputs.send(Event::Output(time));
            }
        })?;
        Ok(Vec::new())
    });
    // On a thread of its own, so that FFmpeg never waits for it.
    let reporter = thread::spawn(move || report(&received, length, callback));

    // With FFmpeg gone, one way or the other, all threads come to an end.
    let status = child.wait();
    let (messages, progress) = (joined(messages), joined(progress));
    let incomplete = incomplete.get();
    if incomplete.is_none() && status.as_ref().is_ok_and(ExitStatus::success) {
        let _ = events.send(Event::Success);
    }
    drop(events);
    if reporter.join().is_err() {
        log::warn!("The progress callback panicked");
    }
    let status = status.context("Failed to wait for FFmpeg process")?;
    progress?;
    let messages = messages?;
    let messages = String::from_utf8_lossy(&messages);
    log::debug!("Messages of FFmpeg:\n{messages}");
    if incomplete.is_some() || !status.success() {
        // Encoders print up to 20 lines of statistics after the reason. What
        // FFmpeg tells about itself and the files is indented: its build, and
        // metadata such as the place of a recording, which is not for an error.
        let told = |line: &&str| !line.is_empty() && !line.starts_with(' ');
        let lines: Vec<_> = messages.lines().filter(told).collect();
        let mut last = lines[lines.len().saturating_sub(30)..].join("\n");
        if let Some(reason) = incomplete.filter(|reason| !last.contains(*reason)) {
            last = format!("{reason}\n{last}");
        }
        return Err(Failed {
            status,
            last,
            incomplete: incomplete.is_some(),
        }
        .into());
    }
    Ok(())
}

/// An FFmpeg that ended without success.
#[derive(Debug)]
struct Failed {
    status: ExitStatus,
    last: String,
    /// Whether it said that it could not write the end of the output, or not read
    /// that of an input.
    incomplete: bool,
}

impl std::fmt::Display for Failed {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        let Self { status, last, .. } = self;
        write!(f, "FFmpeg failed ({status}). Its last messages:\n{last}")
    }
}

impl std::error::Error for Failed {}

/// Whether FFmpeg ended with an error that can be the fault of a file. A crash is
/// none, nor is an error of the system, such as a full disk.
fn is_reported(error: &anyhow::Error) -> bool {
    let failed = error.downcast_ref::<Failed>();
    let failed = failed.filter(|failed| !failed.incomplete);
    let Some(code) = failed.and_then(|failed| failed.status.code()) else {
        return false;
    };
    // FFmpeg ends with 255 or 123 if signals stop it, and Windows with 3 if it
    // gives up. Else the code is that of the error, below zero. Unix keeps only
    // the last byte.
    let error_number = if cfg!(unix) {
        256 - code
    } else {
        code.wrapping_neg()
    };
    // No such file, input or output error, try again (35 on macOS), out of
    // memory, no permission, too many open files (2), file too large, no space
    // left, and, on Linux, disk quota exceeded.
    let of_system = [2, 5, 11, 35, 12, 13, 23, 24, 27, 28, 122].contains(&error_number);
    !of_system && ![3, 123, 255].contains(&code) && !may_recover(error)
}

/// Whether `error` tells nothing about the file: FFmpeg did not run, or not to
/// its end, or it failed because of the system.
pub(crate) fn is_no_verdict(error: &anyhow::Error) -> bool {
    error.is::<std::io::Error>() || (error.is::<Failed>() && !is_reported(error))
}

/// Fail with `reason` if the file can be at fault, and else with how it ended.
fn ensure_success(output: &Output, reason: impl FnOnce() -> String) -> Result<()> {
    if output.status.success() {
        return Ok(());
    }
    let last = String::from_utf8_lossy(&output.stderr).trim().to_string();
    let status = output.status;
    let failed = anyhow::Error::from(Failed {
        status,
        last,
        incomplete: false,
    });
    ensure!(!is_reported(&failed), reason());
    Err(failed)
}

/// Whether `error` is a crash of FFmpeg, which another run may not have. What
/// FFmpeg reports itself, such as an unknown filter, comes again.
pub(crate) fn may_recover(error: &anyhow::Error) -> bool {
    error.downcast_ref::<Failed>().is_some_and(|failed| {
        #[cfg(unix)]
        return std::os::unix::process::ExitStatusExt::signal(&failed.status).is_some();
        // Windows ends a crashed process with an error of its own (`NTSTATUS`),
        // 0xC0000005 for example. FFmpeg's errors are small negative numbers.
        #[cfg(not(unix))]
        return failed
            .status
            .code()
            .is_some_and(|code| (0xC000_0000..0xD000_0000).contains(&(code as u32)));
    })
}

/// Turn events into calls of `callback`, until there are no more. It gets the
/// newest state only, so that a slow one does not fall behind.
fn report(events: &mpsc::Receiver<Event>, length: Length, callback: impl Fn(f64, String)) {
    let mut inputs = 0.0;
    let mut reached = 0.0;
    while let Ok(event) = events.recv() {
        let mut output = None;
        for event in std::iter::once(event).chain(events.try_iter()) {
            match event {
                Event::Input(length) => inputs += length,
                Event::Output(time) => output = Some(time),
                Event::Success => return callback(100.0, "Processing: 100.0%".to_string()),
            }
        }
        let Some(time) = output else { continue };
        let total = match length {
            Length::Seconds(seconds) => seconds,
            Length::Inputs { speed, .. } => inputs / speed,
        };
        if total > 0.0 {
            // 100% is for success. The length may be a bit off, too.
            let percent = (time / total * 100.0).min(99.9);
            if percent > reached {
                reached = percent;
                callback(percent, format!("Processing: {percent:.1}%"));
            }
        } else {
            callback(0.0, format!("Processing: {time:.1} s done"));
        }
    }
}

/// Whether FFmpeg says that it gave up on an input in the middle, because of the disk
/// or the network. Before 6.1 the line begins with the name of the input.
fn is_read_error(line: &[u8], inputs: &[OsString]) -> bool {
    let line = String::from_utf8_lossy(line);
    let line = line.trim_end();
    let name = line.strip_suffix(": Input/output error");
    line.starts_with("[in#") && line.contains("] Error during demuxing: ")
        || name.is_some_and(|name| inputs.iter().any(|input| input.to_string_lossy() == name))
}

/// The length in a line such as `  Duration: 00:01:02.50, start: 0.000000, ...`,
/// which FFmpeg prints for each input. NaN if it is `N/A`.
fn input_length(line: &[u8]) -> Option<f64> {
    let line = std::str::from_utf8(line).ok()?;
    let clock = line.trim_start().strip_prefix("Duration: ")?;
    let clock = clock.split(',').next()?;
    let add = |sum: f64, part: &str| sum * 60.0 + part.parse().unwrap_or(f64::NAN);
    Some(clock.split(':').fold(0.0, add))
}

/// The time in a line such as `out_time_us=1500000`, in seconds. `None` for any
/// other line, and for `N/A` or 0, before FFmpeg has written something.
fn output_time(line: &[u8]) -> Option<f64> {
    let line = std::str::from_utf8(line).ok()?;
    let time = line.trim_end().strip_prefix("out_time_us=")?;
    let time: f64 = time.parse().ok()?;
    (time > 0.0).then_some(time / 1e6)
}

/// Give `pipe` to `take` line by line to its end, whatever is in it. Long lines
/// come in parts.
fn read_lines(pipe: impl Read, mut take: impl FnMut(&[u8])) -> std::io::Result<()> {
    let mut pipe = BufReader::new(pipe);
    let mut line = Vec::new();
    while pipe.by_ref().take(4096).read_until(b'\n', &mut line)? > 0 {
        take(&line);
        line.clear();
    }
    Ok(())
}

type Reader = JoinHandle<std::io::Result<Vec<u8>>>;

/// Read messages to their end on a thread, so that a full pipe never blocks, and
/// return what [`Messages`] keeps of them. Each line goes to `take`, too.
fn read_messages(
    pipe: impl Read + Send + 'static,
    mut take: impl FnMut(&[u8]) + Send + 'static,
) -> Reader {
    thread::spawn(move || {
        let mut messages = Messages::default();
        read_lines(pipe, |line| {
            messages.add(line);
            take(line);
        })?;
        Ok(messages.into_bytes())
    })
}

fn joined(reader: Reader) -> Result<Vec<u8>> {
    let bytes = reader.join().map_err(|_| anyhow!("A reader panicked"))?;
    bytes.context("Could not read what the program printed")
}

/// The first and the last messages of a program, up to 64 KiB with the note on
/// what is left out: over a damaged file FFmpeg can print gigabytes.
#[derive(Default)]
struct Messages {
    first: Vec<u8>,
    last: VecDeque<u8>,
    left_out: usize,
    /// Whether `last` begins in the middle of a line.
    cut: bool,
}

impl Messages {
    const HALF: usize = 32 * 1024 - 32;

    fn add(&mut self, bytes: &[u8]) {
        let room = Self::HALF - self.first.len();
        let (first, last) = bytes.split_at(room.min(bytes.len()));
        self.first.extend(first);
        self.last.extend(last);
        let excess = self.last.len().saturating_sub(Self::HALF);
        if let Some(byte) = self.last.drain(..excess).next_back() {
            self.cut = byte != b'\n';
        }
        self.left_out += excess;
    }

    fn into_bytes(mut self) -> Vec<u8> {
        let mut bytes = self.first;
        if self.left_out > 0 {
            // Go on with a whole line: the rest of one does not show whether it
            // was indented, as private metadata is.
            let mut left = self.left_out;
            if self.cut {
                let end = self.last.iter().position(|&byte| byte == b'\n');
                let rest = end.map_or(self.last.len(), |end| end + 1);
                self.last.drain(..rest);
                left += rest;
            }
            bytes.extend(format!("\n[{left} bytes left out]\n").bytes());
        }
        bytes.extend(self.last);
        bytes
    }
}

/// A process that is killed, if it still runs, and reaped when dropped, so that
/// no way out of a run can leave it behind.
struct Running(Child);

impl Running {
    /// Wait for the process to end, or until [`interrupt_flag`] is set. Either
    /// way it is gone afterwards.
    fn wait(mut self) -> Result<ExitStatus> {
        loop {
            if let Some(status) = self.0.try_wait()? {
                return Ok(status);
            }
            ensure_not_interrupted()?;
            thread::sleep(Duration::from_millis(50));
        }
    }
}

impl Drop for Running {
    fn drop(&mut self) {
        // Both do nothing for a process that `wait` has seen the end of.
        if let Err(e) = self.0.kill().and_then(|()| self.0.wait()) {
            log::warn!("Could not stop process {pid}: {e}", pid = self.0.id());
        }
    }
}

/// How the encoder is told to spend bits. One or the other: with both, x264 and
/// x265 ignore the bitrate, and VP9 and AV1 only cap the quality with it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RateControl {
    /// Constant quality (`-crf`).
    Crf(u8),
    /// Average bitrate in Mbps (`-b:v`).
    Bitrate(u32),
}

impl RateControl {
    /// Whether to send this to `codec`. `-crf` only goes to encoders measured to
    /// act on it; others ignore it (ProRes, rav1e, the hardware ones).
    pub(crate) fn suits(self, codec: &str) -> bool {
        match self {
            // FFmpeg only hands SVT-AV1 a CRF above 0; 0 means its default.
            Self::Crf(0) if codec == "libsvtav1" => false,
            Self::Crf(crf) => match codec {
                "libx264" | "libx265" => crf <= 51,
                "libvpx-vp9" | "libaom-av1" | "libsvtav1" => crf <= 63,
                _ => false,
            },
            // FFmpeg reads `-b:v 0` as unset. Every ProRes encoder (prores,
            // prores_aw, prores_ks, ...) takes its bit budget from the profile.
            Self::Bitrate(mbps) => mbps != 0 && codec != "copy" && !codec.starts_with("prores"),
        }
    }
}

/// Make samples follow their timestamps, from zero on. By default a hole has to
/// reach 100 ms before it is filled.
const SYNC_AUDIO: &str = "aresample=async=1:min_hard_comp=0.03:first_pts=0";
/// The format that stitched clips share.
const STITCH_AUDIO: &str = "aresample=48000,aformat=channel_layouts=stereo";

#[derive(Debug, Clone)]
pub(crate) struct StitchAudio {
    /// Which of the sound tracks of the clip, from 0 on.
    pub track: usize,
    /// Audio start relative to the picture. A missing track is silent.
    pub offset: Option<f64>,
    /// Length of the picture this clip gives the stitch, in seconds, before a
    /// speed change.
    pub duration: f64,
}

impl StitchAudio {
    /// The sound of input `input` from the start of its picture on, with silence
    /// up to the end of the picture. `format` are filters to convert it with.
    fn padded(&self, input: usize, format: &str) -> Option<String> {
        let (offset, duration) = (self.offset?, self.duration);
        // If no sample is left, `apad` puts out silence without timestamps,
        // which concat refuses. So count the samples.
        Some(format!(
            "[{input}:a:{track}]asetpts=PTS-STARTPTS+({offset})/TB,{SYNC_AUDIO},\
             {format}apad=whole_dur={duration},asetpts=N/SR/TB",
            track = self.track
        ))
    }

    /// The sound of input `input` in the format that stitched clips share, or
    /// silence, just as long as the picture.
    fn stitched(&self, input: usize) -> String {
        let source = self
            .padded(input, &format!("{STITCH_AUDIO},"))
            .unwrap_or_else(|| "anullsrc=r=48000:cl=stereo".to_string());
        // Concat uses the longest stream to decide the next cut.
        format!(
            "{source},atrim=duration={duration}",
            duration = self.duration
        )
    }
}

/// The factors by which the speed can change. Far beyond, times are no longer
/// numbers that FFmpeg can use.
pub const SPEEDS: std::ops::RangeInclusive<f64> = 0.001..=100_000.0;
pub(crate) const SPEEDS_HELP: &str = "must be between 0.001 and 100000";

/// Filters that change the speed of sound but not its pitch. One `atempo` covers
/// 0.5-2.0; they are chained for anything beyond.
///
/// To slow sound down, `atempo` repeats pieces of it, also before the moment they
/// belong to. At a speed of 1/n it is early by about (n - 1) * 33 ms, somewhat
/// more below 44.1 kHz. The delay makes up for it, and moves the end as well: see
/// [`sound_end`].
fn atempo_filters(multiplier: f64) -> Vec<String> {
    let mut filters = Vec::new();
    let mut rest = multiplier;
    while rest > 2.0 {
        filters.push("atempo=2.0".to_string());
        rest /= 2.0;
    }
    while rest < 0.5 {
        filters.push("atempo=0.5".to_string());
        rest *= 2.0;
    }
    filters.push(format!("atempo={rest}"));
    if multiplier < 1.0 {
        let early = 0.033 * (1.0 / multiplier - 1.0);
        filters.push(format!("asetpts=PTS+{early}/TB,{SYNC_AUDIO}"));
    }
    filters
}

/// A filter that ends slowed down sound where it would end without the delay of
/// [`atempo_filters`]. `length` is that of the source in seconds, 0 if unknown.
pub(crate) fn sound_end(length: f64, speed: f64) -> Option<String> {
    (speed < 1.0 && length > 0.0).then(|| format!("atrim=end={end}", end = length / speed))
}

/// The sound for a finished `picture`, from the clips it was made of: `speed`
/// times as fast and `delay` seconds late. A single clip can have several tracks,
/// each of which keeps its format, and may go on after the picture, up to `length`
/// seconds of the source. Of more clips there is one track each, to be joined.
pub(crate) struct AddedSound<'a> {
    pub(crate) picture: &'a Path,
    pub(crate) clips: Vec<&'a Path>,
    pub(crate) sounds: Vec<StitchAudio>,
    pub(crate) length: f64,
    pub(crate) speed: f64,
    pub(crate) delay: f64,
}

impl AddedSound<'_> {
    /// Write the picture, unchanged, and the sound to `output`. For `progress`
    /// see [`FFmpegCommand::execute`].
    pub(crate) fn add(
        &self,
        output: &Path,
        progress: impl Fn(f64, String) + Send + 'static,
    ) -> Result<()> {
        let parts = self.clips.iter().zip(&self.sounds);
        let total: f64 = parts.map(|(_, sound)| sound.duration).sum();
        let length = Length::Seconds(total / self.speed);
        follow(&mut self.command(true, output)?, length, progress)
    }

    /// Whether the sound is why [`add`](Self::add) failed with `error` (see
    /// [`fails_for_sound`]).
    pub(crate) fn is_to_blame(&self, error: &anyhow::Error, output: &Path) -> bool {
        fails_for_sound(error, output, |sound, output| self.command(sound, output))
    }

    fn command(&self, with_sound: bool, output: &Path) -> Result<Command> {
        let mut command = tool("ffmpeg");
        command.args(["-y", "-hide_banner", "-loglevel", "error"]);
        command
            .args(PROGRESS)
            .arg("-i")
            .arg(absolutize(self.picture));
        for clip in &self.clips {
            command.arg("-i").arg(absolutize(clip));
        }
        command.args(["-map", "0:v:0"]);
        if with_sound {
            let tracks = self.tracks()?;
            command.args(["-filter_complex", &tracks.join(";")]);
            for (output, sound) in self.sounds.iter().enumerate().take(tracks.len()) {
                command.args(["-map", &format!("[a{output}]")]);
                if tracks.len() > 1 {
                    command.args(keep_track_name(output, 1, sound.track));
                }
            }
        }
        command.args(["-c:v", "copy"]).args(metadata_of(0, output));
        // Audio encoders start a little before zero. In these formats FFmpeg would
        // move the picture to make up for that.
        if has_extension(output, &["mkv", "webm", "avi", "wmv", "asf"]) {
            command.args(["-avoid_negative_ts", "disabled"]);
        }
        command.arg(absolutize(output));
        Ok(command)
    }

    /// The filters that make each track of the output, `[a0]` and so on.
    fn tracks(&self) -> Result<Vec<String>> {
        // Input 0 is the picture.
        let sources = if self.clips.len() == 1 {
            let padded = self.sounds.iter().map(|sound| sound.padded(1, ""));
            let padded: Option<Vec<_>> = padded.collect();
            padded.context("The clip has no sound")?
        } else {
            let mut graph = String::new();
            let mut parts = String::new();
            for (input, sound) in (1..).zip(&self.sounds) {
                graph.push_str(&format!("{part}[p{input}];", part = sound.stitched(input)));
                parts.push_str(&format!("[p{input}]"));
            }
            let count = self.clips.len();
            vec![format!("{graph}{parts}concat=n={count}:v=0:a=1")]
        };
        let mut filters = String::new();
        if self.speed != 1.0 {
            for filter in atempo_filters(self.speed)
                .into_iter()
                .chain(sound_end(self.length, self.speed))
            {
                filters.push_str(&format!(",{filter}"));
            }
        }
        let delay = self.delay;
        let track =
            |(output, source)| format!("{source}{filters},asetpts=PTS+{delay}/TB[a{output}]");
        Ok(sources.into_iter().enumerate().map(track).collect())
    }
}

/// The metadata of a file in the text form that FFmpeg reads. What FFmpeg writes in
/// that form loses the lines after a carriage return.
fn metadata_text(tags: &Value) -> String {
    let mut text = ";FFMETADATA1\n".to_string();
    let tags = tags.as_object().into_iter().flatten();
    for (key, value) in tags.filter_map(|(key, value)| Some((key, value.as_str()?))) {
        for (part, end) in [(key.as_str(), '='), (value, '\n')] {
            for c in part.chars() {
                if matches!(c, '=' | ';' | '#' | '[' | '\\' | '\n' | '\r') {
                    text.push('\\');
                }
                text.push(c);
            }
            text.push(end);
        }
        // FFmpeg would take the next line for a part of this one.
        if value.ends_with('\\') {
            text.push('\n');
        }
    }
    text
}

/// Whether an MP4 is written in fragments. The times in those are not on the same
/// line as the lengths that `ffprobe` gives.
fn is_fragmented(path: &Path) -> std::io::Result<bool> {
    let mut file = std::fs::File::open(path)?;
    let mut head = [0; 8];
    // The parts of a file, each with its size and its name.
    while file.read_exact(&mut head).is_ok() {
        let [a, b, c, d, name @ ..] = head;
        let rest = match u32::from_be_bytes([a, b, c, d]) {
            1 => {
                file.read_exact(&mut head)?;
                u64::from_be_bytes(head).checked_sub(16)
            }
            size => u64::from(size).checked_sub(8),
        };
        // 0 means up to the end of the file. Other sizes that do not even hold the
        // head are wrong, and then so is all that follows.
        let Some(rest) = rest else { break };
        if &name == b"moof" {
            let end = file.stream_position()?.saturating_add(rest);
            return Ok(end <= file.metadata()?.len());
        }
        file.seek(SeekFrom::Current(rest.try_into().unwrap_or(i64::MAX)))?;
    }
    Ok(false)
}

/// Options that give `output` the metadata of an input, but the chapters of the first
/// one: without a word on them, those of a clip would be used, whatever the speed.
pub(crate) fn metadata_of(input: usize, output: &Path) -> Vec<String> {
    let input = input.to_string();
    let mut options = vec!["-map_metadata", &input, "-map_chapters", "0"];
    if is_mp4_family(output) {
        options.extend(["-movflags", "use_metadata_tags+faststart"]);
    }
    options.into_iter().map(String::from).collect()
}

/// Options that give HEVC in an MP4 or MOV the tag that Apple's players ask for.
pub(crate) fn hevc_tag(output: &Path) -> &'static [&'static str] {
    if is_mp4_family(output) {
        &["-tag:v", "hvc1"]
    } else {
        &[]
    }
}

/// Options that give track `output` the name and the language of a sound track of
/// an input. Filters lose them.
fn keep_track_name(output: usize, input: usize, track: usize) -> [String; 2] {
    [
        format!("-map_metadata:s:a:{output}"),
        format!("{input}:s:a:{track}"),
    ]
}

/// Whether the sound is why a command that writes `output` failed with `error`:
/// whether `command`, written nowhere, fails with the sound and works without. So
/// a full disk is no reason, and neither is a crash.
fn fails_for_sound(
    error: &anyhow::Error,
    output: &Path,
    command: impl Fn(bool, &Path) -> Result<Command>,
) -> bool {
    if !is_reported(error) {
        return false;
    }
    // The extension tells FFmpeg the format. Windows itself takes a file with
    // the name NUL for its null device, except for newer versions.
    let Ok(dir) = tempfile::tempdir() else {
        return false;
    };
    let mut nowhere = dir.path().join("NUL");
    if let Some(extension) = output.extension() {
        nowhere.set_extension(extension);
    }
    #[cfg(unix)]
    let _ = std::os::unix::fs::symlink("/dev/null", &nowhere);
    log::info!("That failed; testing the sound");
    let test = |sound| {
        follow(
            &mut command(sound, &nowhere)?,
            Length::Seconds(0.0),
            |_, _| {},
        )
    };
    // Where it is an ordinary file after all, that has to have room to grow: it
    // can hit the end of the disk, or the greatest size of a file.
    let had_room = || {
        let twice = || {
            let file = std::fs::File::open(&nowhere)?;
            let mut end = std::fs::OpenOptions::new().append(true).open(&nowhere)?;
            let length = file.metadata()?.len();
            std::io::copy(&mut file.take(length), &mut end)
        };
        !nowhere.is_file() || twice().is_ok()
    };
    test(false).is_ok()
        // What the first test wrote there does not count.
        && (!nowhere.is_file() || std::fs::File::create(&nowhere).is_ok())
        && test(true).is_err_and(|e| is_reported(&e))
        && had_room()
}

/// FFmpeg command builder with fluent interface
#[derive(Debug, Clone)]
pub struct FFmpegCommand {
    inputs: Vec<PathBuf>,
    output: PathBuf,
    video_filters: Vec<String>,
    audio_filters: Vec<String>,
    video_codec: Option<String>,
    audio_codec: Option<String>,
    rate: Option<RateControl>,
    preset: Option<String>,
    threads: Option<usize>,
    overwrite: bool,
    extra_args: Vec<String>,
    metadata_args: Vec<String>,
    hw_accel: Option<String>,
    /// When set (with multiple inputs), each input is normalized to this
    /// `(width, height, fps)` and concatenated via the concat filter so clips
    /// of differing resolution/orientation can be stitched into one output.
    concat_normalize: Option<(u32, u32, String)>,
    concat_audio: Vec<StitchAudio>,
    /// Appended to each stitched input's `scale` filter: further `scale`
    /// options and a `format` restriction that fix how the clip is read and
    /// what reaches the concat filter. Empty leaves both to ffmpeg.
    concat_input_pin: String,
    /// Known length of the output in seconds, for progress.
    total_duration: Option<f64>,
    /// How much shorter than the inputs the output is, for progress.
    speed: f64,
    /// When set, the output carries no audio (audio is neither filtered nor
    /// mapped). Used for stabilization intermediates.
    video_only: bool,
    /// Working directory for the ffmpeg process. Lets filter option values
    /// reference files by name (avoiding filtergraph path-escaping pitfalls with
    /// colons/backslashes in absolute paths).
    working_dir: Option<PathBuf>,
    /// When set, disable ffmpeg's automatic rotation (`-noautorotate`) on every
    /// input, so footage keeps its stored orientation.
    no_autorotate: bool,
    /// The film in each input (see [`Probe::film`]). Empty: the first picture.
    films: Vec<String>,
    /// Metadata for the output, in the form of [`Probe::metadata`].
    metadata: Option<PathBuf>,
    /// Which sound tracks of a single input to keep. None leaves that to FFmpeg, but
    /// takes only the first one if there are filters for it.
    sound_tracks: Vec<usize>,
    /// The sound tracks that FFmpeg must not choose.
    unusable: Vec<usize>,
}

impl FFmpegCommand {
    pub fn new(input: impl AsRef<Path>, output: impl AsRef<Path>) -> Self {
        Self::new_multi(vec![input.as_ref().to_path_buf()], output)
    }

    /// Create a command with multiple inputs. When combined with
    /// [`concat_normalize`](Self::concat_normalize) the inputs are stitched
    /// together into a single output.
    pub fn new_multi(inputs: Vec<PathBuf>, output: impl AsRef<Path>) -> Self {
        Self {
            inputs,
            output: output.as_ref().to_path_buf(),
            video_filters: Vec::new(),
            audio_filters: Vec::new(),
            video_codec: None,
            audio_codec: None,
            rate: None,
            preset: None,
            threads: None,
            overwrite: false,
            extra_args: Vec::new(),
            metadata_args: Vec::new(),
            hw_accel: None,
            concat_normalize: None,
            concat_audio: Vec::new(),
            concat_input_pin: String::new(),
            total_duration: None,
            speed: 1.0,
            video_only: false,
            working_dir: None,
            no_autorotate: false,
            films: Vec::new(),
            metadata: None,
            sound_tracks: Vec::new(),
            unusable: Vec::new(),
        }
    }

    /// Stitch multiple inputs into one output: each input is scaled (preserving
    /// aspect, padded if needed), auto-rotated, set to `fps`, then concatenated.
    /// Configured video filters (e.g. a LUT) are applied once after the join.
    /// The processor can supply audio timing to join sound along with picture.
    pub fn concat_normalize(mut self, width: u32, height: u32, fps: &str) -> Self {
        self.concat_normalize = Some((width, height, fps.to_string()));
        self
    }

    pub(crate) fn concat_audio(mut self, clips: Vec<StitchAudio>) -> Self {
        self.concat_audio = clips;
        self
    }

    /// Pin how each stitched input is read and handed to the concat filter:
    /// `pin` continues the per-input `scale` filter (see
    /// [`concat_normalize`](Self::concat_normalize)).
    pub fn concat_input_pin(mut self, pin: &str) -> Self {
        self.concat_input_pin = pin.to_string();
        self
    }

    /// Provide the length of the output in seconds, after any change of speed,
    /// for the percentages of [`execute`](Self::execute). Without it they count
    /// on the length of the first input, or of all if they are stitched, by the
    /// factor of [`speed`](Self::speed).
    pub fn total_duration(mut self, seconds: f64) -> Self {
        self.total_duration = Some(seconds);
        self
    }

    /// Filter these streams, one for each input, and not the first pictures.
    pub(crate) fn films(mut self, films: Vec<String>) -> Self {
        self.films = films;
        self
    }

    /// Keep these sound tracks of a single input.
    pub(crate) fn sound_tracks(mut self, tracks: Vec<usize>) -> Self {
        self.sound_tracks = tracks;
        self
    }

    /// Leave the choice to FFmpeg, but not of these sound tracks of a single input.
    pub(crate) fn without_sound_tracks(mut self, tracks: Vec<usize>) -> Self {
        self.unusable = tracks;
        self
    }

    /// Whether FFmpeg can choose the streams itself, as no filter needs one.
    pub(crate) fn is_plain(&self) -> bool {
        self.concat_normalize.is_none()
            && self.video_filters.is_empty()
            && self.audio_filters.is_empty()
    }

    /// The sound of a single input: the graph that filters it, empty if there are
    /// no filters, and the options that map it.
    fn sound(&self) -> (String, Vec<String>) {
        let filters = self.audio_filters.join(",");
        let tracks: Vec<_> = match &self.sound_tracks[..] {
            [] if filters.is_empty() => vec![(0, "0:a?".to_string(), String::new())],
            [] => vec![(0, "0:a".to_string(), "[a]".to_string())],
            tracks => tracks
                .iter()
                .map(|&track| (track, format!("0:a:{track}"), format!("[a{track}]")))
                .collect(),
        };
        let mut graph = Vec::new();
        let mut options = Vec::new();
        for (output, (track, source, label)) in tracks.into_iter().enumerate() {
            if filters.is_empty() {
                options.extend(["-map".to_string(), source]);
                continue;
            }
            graph.push(format!("[{source}]{filters}{label}"));
            options.extend(["-map".to_string(), label]);
            if self.sound_tracks.len() > 1 {
                options.extend(keep_track_name(output, 0, track));
            }
        }
        (graph.join("; "), options)
    }

    fn film(&self, input: usize) -> &str {
        self.films.get(input).map_or("v", String::as_str)
    }

    /// The options with which a probe gets the picture that this command takes
    /// from a single input: a filter gets the film, else FFmpeg chooses.
    pub(crate) fn picture_stream(&self) -> Vec<String> {
        if self.video_filters.is_empty() {
            ["-an", "-sn", "-dn"].map(String::from).to_vec()
        } else {
            map_film(self.film(0))
        }
    }

    /// Drop audio entirely: do not build audio filters, and map only video.
    pub fn video_only(mut self) -> Self {
        self.video_only = true;
        self
    }

    /// Run ffmpeg from this working directory, so filter option values can
    /// reference files by name and avoid filtergraph path-escaping issues.
    pub fn current_dir(mut self, dir: impl AsRef<Path>) -> Self {
        self.working_dir = Some(dir.as_ref().to_path_buf());
        self
    }

    /// Disable ffmpeg's automatic rotation on every input (`-noautorotate`), so
    /// the stored orientation is kept as-is.
    pub fn disable_autorotate(mut self) -> Self {
        self.no_autorotate = true;
        self
    }

    /// Normalize a single input to `width`x`height` at `fps`, scaling to fit
    /// (preserving aspect), padding, with square pixels and a common frame rate.
    /// Intended as the first filter so later filters (and stabilization) operate
    /// on the common frame, and so per-segment stabilized clips share a frame
    /// rate / time base before a stream-copy concat. This is the per-clip
    /// equivalent of [`concat_normalize`](Self::concat_normalize).
    pub fn scale_pad(mut self, width: u32, height: u32, fps: &str) -> Self {
        self.video_filters.push(format!(
            "scale={width}:{height}:force_original_aspect_ratio=decrease,\
             pad={width}:{height}:(ow-iw)/2:(oh-ih)/2,setsar=1,fps={fps}"
        ));
        self
    }

    /// Set video codec
    pub fn video_codec(mut self, codec: &str) -> Self {
        self.video_codec = Some(codec.to_string());
        self
    }

    /// Set audio codec
    pub fn audio_codec(mut self, codec: &str) -> Self {
        self.audio_codec = Some(codec.to_string());
        self
    }

    /// Set the rate control; `None` leaves it to the encoder.
    pub fn rate_control(mut self, rate: Option<RateControl>) -> Self {
        self.rate = rate;
        self
    }

    /// Set video bitrate in Mbps. Replaces a quality set earlier.
    pub fn bitrate(self, mbps: u32) -> Self {
        self.rate_control(Some(RateControl::Bitrate(mbps)))
    }

    /// Set quality (CRF value, 0-51 for x264/x265). Replaces a bitrate set
    /// earlier.
    pub fn quality(self, crf: u8) -> Self {
        self.rate_control(Some(RateControl::Crf(crf)))
    }

    /// Write to `path` instead. Its extension must be the original one, which
    /// [`preserve_metadata`](Self::preserve_metadata) has already looked at.
    pub(crate) fn output(mut self, path: &Path) -> Self {
        self.output = path.to_path_buf();
        self
    }

    /// Set encoding preset (ultrafast, fast, medium, slow, veryslow)
    pub fn preset(mut self, preset: &str) -> Self {
        self.preset = Some(preset.to_string());
        self
    }

    /// Set number of threads
    pub fn threads(mut self, count: usize) -> Self {
        self.threads = Some(count);
        self
    }

    /// Enable overwrite without asking
    pub fn overwrite(mut self) -> Self {
        self.overwrite = true;
        self
    }

    /// Enable hardware acceleration
    pub fn hardware_accel(mut self, method: &str) -> Self {
        self.hw_accel = Some(method.to_string());
        self
    }

    /// Add a video filter
    pub fn video_filter(mut self, filter: &str) -> Self {
        self.video_filters.push(filter.to_string());
        self
    }

    /// Add an audio filter
    pub fn audio_filter(mut self, filter: &str) -> Self {
        self.audio_filters.push(filter.to_string());
        self
    }

    /// Fill the time before the sound starts, and holes in it, with silence:
    /// `atempo` counts samples and ignores timestamps.
    pub(crate) fn pad_audio_start(self) -> Self {
        self.audio_filter(SYNC_AUDIO)
    }

    /// Set video speed (affects both video and audio).
    ///
    /// `setpts` only rescales timestamps, so a speed-up on its own keeps every
    /// source frame and inflates the frame rate (a 10x speed-up of 30fps would
    /// emit a ~300fps file with all frames re-encoded). When `output_fps` is
    /// given, a trailing `fps` filter resamples the retimed stream back to that
    /// rate: a speed-up then drops frames (a shorter clip at a normal fps) and a
    /// slow-down duplicates them. Pass `None` to keep the raw retimed stream.
    ///
    /// If `has_audio` is false, only video speed is adjusted. A multiplier outside
    /// of [`SPEEDS`] is ignored with a warning.
    pub fn speed(mut self, multiplier: f64, has_audio: bool, output_fps: Option<&str>) -> Self {
        if !SPEEDS.contains(&multiplier) {
            log::warn!("Ignoring invalid speed {multiplier:?}; {SPEEDS_HELP}");
            return self;
        }
        if multiplier != 1.0 {
            self.speed *= multiplier;
            // Video speed adjustment. Speed factors are written with `{}`, the
            // shortest exact form, never rounded: 1/6 as 0.1667 stretches the
            // timeline enough to skip a frame every ~5000.
            self.video_filters.push(format!("setpts=PTS/{multiplier}"));
            // FFmpeg would copy the chapters with their old times.
            self.metadata_args
                .extend(["-map_chapters", "-1"].map(String::from));

            // Resample the retimed stream to a sane frame rate so the output fps
            // does not scale with the speed multiplier. Placed right after
            // setpts so any later per-frame filters (e.g. a LUT) only process
            // the frames that survive decimation.
            if let Some(fps) = output_fps {
                self.video_filters.push(format!("fps={fps}"));
            }

            // Audio speed adjustment (with pitch correction) - only if audio exists
            if has_audio {
                self.audio_filters.extend(atempo_filters(multiplier));
            }
        }
        self
    }

    /// Apply contrast adjustment
    pub fn contrast(mut self, value: f32) -> Self {
        self.video_filters.push(format!("eq=contrast={:.2}", value));
        self
    }

    /// Apply saturation adjustment
    pub fn saturation(mut self, value: f32) -> Self {
        self.video_filters
            .push(format!("eq=saturation={:.2}", value));
        self
    }

    /// Apply both contrast and saturation
    pub fn color_enhance(mut self, contrast: f32, saturation: f32) -> Self {
        self.video_filters.push(format!(
            "eq=contrast={:.2}:saturation={:.2}",
            contrast, saturation
        ));
        self
    }

    /// Apply a 3D LUT.
    pub fn lut3d(mut self, lut_file: impl AsRef<Path>) -> Self {
        let file = filter_quote(&lut_file.as_ref().to_string_lossy());
        self.video_filters.push(format!("lut3d=file={file}"));
        self
    }

    /// Apply video stabilization
    pub fn stabilize(mut self) -> Self {
        self.video_filters.push("deshake".to_string());
        self
    }

    /// Auto-rotate based on metadata
    pub fn auto_rotate(self) -> Self {
        // autorotate is enabled by default in FFmpeg
        // We don't need to add it explicitly
        self
    }

    /// Rotate video (0=90CCW, 1=90CW, 2=180)
    pub fn rotate(mut self, direction: u8) -> Self {
        match direction {
            0 => self.video_filters.push("transpose=0".to_string()),
            1 => self.video_filters.push("transpose=1".to_string()),
            2 => self
                .video_filters
                .push("transpose=2,transpose=2".to_string()),
            _ => {}
        }
        self
    }

    /// Scale video
    pub fn scale(mut self, width: i32, height: i32) -> Self {
        self.video_filters
            .push(format!("scale={}:{}", width, height));
        self
    }

    /// Crop video
    pub fn crop(mut self, width: u32, height: u32, x: u32, y: u32) -> Self {
        self.video_filters
            .push(format!("crop={}:{}:{}:{}", width, height, x, y));
        self
    }

    /// Apply denoising
    pub fn denoise(mut self, strength: u8) -> Self {
        self.video_filters.push(format!("nlmeans=s={}", strength));
        self
    }

    /// Apply sharpening
    pub fn sharpen(mut self, strength: f32) -> Self {
        self.video_filters.push(format!(
            "unsharp=5:5:{:.2}:5:5:{:.2}",
            strength,
            strength * 0.5
        ));
        self
    }

    /// Apply vibrance (intelligent saturation)
    pub fn vibrance(mut self, intensity: f32) -> Self {
        // FFmpeg vibrance filter: intensity range is typically -2 to 2
        // Positive values increase vibrance, negative decrease
        self.video_filters
            .push(format!("vibrance=intensity={:.2}", intensity));
        self
    }

    /// Apply a haze-removal grade ("dehaze") of the given strength.
    ///
    /// Atmospheric haze lifts the black point and washes out contrast and
    /// colour. There is no native ffmpeg dehaze filter, so this approximates one
    /// (DaVinci-style): pull the black point down with `curves` to remove the
    /// veil, add contrast/saturation with `eq` (nudging gamma up so the lifted
    /// blacks don't crush the midtones), then restore colour with `vibrance`.
    /// All amounts scale with `strength`, where ~0.5 is a balanced "medium" and
    /// 1.0 is strong. The strength is clamped to `[0.0, 1.0]`: beyond 1.0 the
    /// derived values would leave their valid ranges (e.g. a black point >= 1.0
    /// makes a non-increasing `curves` point, or vibrance exceeds +/-2), which
    /// FFmpeg rejects.
    pub fn dehaze(mut self, strength: f32) -> Self {
        // `clamp` keeps NaN as NaN (and would emit "NaN" into the filtergraph),
        // so map NaN to 0.0 (no-op) first; clamp then bounds +/-inf to [0, 1].
        let s = if strength.is_nan() {
            0.0
        } else {
            strength.clamp(0.0, 1.0)
        };
        let black_point = 0.10 * s;
        let contrast = 1.0 + 0.15 * s;
        let saturation = 1.0 + 0.35 * s;
        let gamma = 1.0 + 0.06 * s;
        let vibrance = 0.9 * s;
        self.video_filters
            .push(format!("curves=all='{black_point:.3}/0 1/1'"));
        self.video_filters.push(format!(
            "eq=contrast={contrast:.3}:saturation={saturation:.3}:gamma={gamma:.3}"
        ));
        self.video_filters
            .push(format!("vibrance=intensity={vibrance:.3}"));
        self
    }

    /// Apply color curves. The options go to FFmpeg as they are, unlike those of
    /// [`VideoProcessor`](crate::VideoProcessor), which are checked first.
    pub fn curves(mut self, curves_str: &str) -> Self {
        // Curves can be preset names or custom curve definitions
        // Examples: "preset=lighter", "red='0/0 0.5/0.6 1/1'"
        self.video_filters.push(format!("curves={}", curves_str));
        self
    }

    /// Apply color balance (shadows, midtones, highlights)
    pub fn color_balance(
        mut self,
        shadows: (f32, f32, f32),
        midtones: (f32, f32, f32),
        highlights: (f32, f32, f32),
    ) -> Self {
        // Color balance filter adjusts RGB for shadows, midtones, and highlights
        // Values range from -1 to 1
        self.video_filters.push(format!(
            "colorbalance=rs={:.2}:gs={:.2}:bs={:.2}:rm={:.2}:gm={:.2}:bm={:.2}:rh={:.2}:gh={:.2}:bh={:.2}",
            shadows.0, shadows.1, shadows.2,
            midtones.0, midtones.1, midtones.2,
            highlights.0, highlights.1, highlights.2
        ));
        self
    }

    /// Apply hue shift
    pub fn hue_shift(mut self, degrees: f32) -> Self {
        // Hue shift in degrees, can be positive or negative
        self.video_filters.push(format!("hue=h={:.1}", degrees));
        self
    }

    /// Apply CMYK adjustments to color ranges, given as
    /// `"reds=c:m:y:k,yellows=c:m:y:k,..."`. FFmpeg spells that
    /// `reds='c m y k':yellows='c m y k'`.
    pub fn selective_color(mut self, config: &str) -> Self {
        let options = config
            .replace(':', " ")
            .replace('=', "='")
            .replace(',', "':");
        self.video_filters
            .push(format!("selectivecolor={options}'"));
        self
    }

    /// Take the metadata from a file with a [`Probe::metadata`].
    pub(crate) fn metadata(mut self, file: &Path) -> Self {
        let input = self.inputs.len();
        self.metadata = Some(absolutize(file));
        self.metadata_args.extend(metadata_of(input, &self.output));
        self
    }

    /// Preserve metadata. `-movflags use_metadata_tags` is MP4/MOV-specific, so
    /// it's only added for those containers (it errors/warns on MKV/WebM/etc.).
    pub fn preserve_metadata(mut self) -> Self {
        self.metadata_args.push("-map_metadata".to_string());
        self.metadata_args.push("0".to_string());
        if is_mp4_family(&self.output) {
            self.metadata_args.push("-movflags".to_string());
            self.metadata_args.push("use_metadata_tags".to_string());
        }
        self
    }

    /// Add custom FFmpeg arguments
    pub fn custom_args(mut self, args: Vec<String>) -> Self {
        self.extra_args.extend(args);
        self
    }

    /// Pixel format the filtered stream is normalized to before encoding.
    /// ProRes needs 10-bit 4:2:2. x265 gets 10-bit 4:2:0 (Main 10, which it
    /// selects from the pixel format): log sources are 10-bit, and squeezing the
    /// LUT's output back to 8 bits bands visibly in the smooth dark gradients of
    /// night footage. Other web codecs (H.264/VP9/AV1) use 8-bit 4:2:0. Only
    /// `libx265` is widened — the hardware HEVC encoders (`hevc_vaapi`,
    /// `hevc_videotoolbox`) take their own surface formats. This is what converts
    /// the RGB output of filters like lut3d back to something the encoder accepts.
    ///
    /// Note: `--stabilize` still narrows the image to 8 bits, because the vidstab
    /// filters are 8-bit only and ffmpeg auto-inserts the conversion around them.
    /// Only an unstabilized run keeps 10 bits end to end.
    pub(crate) fn output_pixel_format(&self) -> &'static str {
        match self.video_codec.as_deref() {
            Some(codec) if codec.contains("prores") => "yuv422p10le",
            Some(codec) if codec.contains("x265") => "yuv420p10le",
            _ => "yuv420p",
        }
    }

    /// Build the FFmpeg command
    pub fn build(&self) -> Command {
        self.command(&[])
    }

    /// The command with more `global` options.
    fn command(&self, global: &[&str]) -> Command {
        let mut cmd = tool("ffmpeg");

        // Run from the configured working directory, if any.
        if let Some(ref dir) = self.working_dir {
            cmd.current_dir(dir);
        }

        // Global options
        if self.overwrite {
            cmd.arg("-y");
        }
        cmd.args(global);

        // Hardware acceleration (applies to the inputs that follow)
        if let Some(ref hw) = self.hw_accel {
            cmd.args(["-hwaccel", hw]);
        }

        // Input files. Autorotation is on by default per input; `-noautorotate`
        // (an input option, so it precedes each `-i`) disables it.
        // Pass the path as an OsStr so non-UTF-8 paths don't panic.
        for input in &self.inputs {
            if self.no_autorotate {
                cmd.arg("-noautorotate");
            }
            for track in &self.unusable {
                cmd.args([&format!("-discard:a:{track}"), "all"]);
            }
            cmd.arg("-i").arg(input);
        }
        if let Some(file) = &self.metadata {
            cmd.args(["-f", "ffmetadata", "-i"]).arg(file);
        }

        let video_chain = self.video_filters.join(",");
        let out_fmt = self.output_pixel_format();

        if let Some((w, h, ref fps)) = self.concat_normalize {
            // Stitch mode: normalize every input to a common size/fps (scaling
            // down to fit and padding to keep aspect), concatenate them, then
            // apply the shared video filter chain (e.g. the LUT) once.
            let n = self.inputs.len();
            let pin = &self.concat_input_pin;
            let audio = if self.video_only {
                &[]
            } else {
                self.concat_audio.as_slice()
            };
            let timing = if audio.is_empty() {
                format!("fps={fps},setpts=PTS-STARTPTS")
            } else {
                // Round segment lengths on the same zero-based frame grid as audio.
                format!("setpts=PTS-STARTPTS,fps={fps}")
            };
            let mut graph = String::new();
            for i in 0..n {
                // setpts=PTS-STARTPTS rebases each segment to start at 0, which
                // the concat filter requires; otherwise clips with non-zero
                // start PTS (trimmed sources, MP4 edit lists) can produce gaps
                // or non-monotonic-timestamp failures.
                graph.push_str(&format!(
                    "[{i}:{film}]scale={w}:{h}:force_original_aspect_ratio=decrease{pin},\
                     pad={w}:{h}:(ow-iw)/2:(oh-ih)/2,setsar=1,{timing}[v{i}];",
                    film = self.film(i)
                ));
                if let Some(clip) = audio.get(i) {
                    graph.push_str(&format!("{sound}[a{i}];", sound = clip.stitched(i)));
                }
            }
            for i in 0..n {
                graph.push_str(&format!("[v{i}]"));
                if !audio.is_empty() {
                    graph.push_str(&format!("[a{i}]"));
                }
            }
            if audio.is_empty() {
                graph.push_str(&format!("concat=n={n}:v=1[cat]"));
            } else if self.audio_filters.is_empty() {
                graph.push_str(&format!("concat=n={n}:v=1:a=1[cat][a]"));
            } else {
                graph.push_str(&format!(
                    "concat=n={n}:v=1:a=1[cat][acat];[acat]{filters}[a]",
                    filters = self.audio_filters.join(",")
                ));
            }
            // Normalize to a codec-friendly pixel format: RGB-producing filters
            // such as lut3d would otherwise leave the stream as gbrp (planar
            // RGB), which many encoders/players cannot handle.
            if video_chain.is_empty() {
                graph.push_str(&format!(";[cat]format={out_fmt}[v]"));
            } else {
                graph.push_str(&format!(";[cat]{video_chain},format={out_fmt}[v]"));
            }

            cmd.arg("-filter_complex");
            cmd.arg(&graph);
            cmd.args(["-map", "[v]"]);
            if !audio.is_empty() {
                cmd.args(["-map", "[a]"]);
            }
        } else {
            // Single-input mode: apply video/audio filters to input 0.
            let (sound_graph, sound) = if self.video_only {
                Default::default()
            } else {
                self.sound()
            };
            let mut graph = Vec::new();
            if !self.video_filters.is_empty() {
                // The trailing format guards against RGB-producing filters (e.g.
                // lut3d) leaving the output as gbrp, which breaks many encoders.
                graph.push(format!(
                    "[0:{film}]{video_chain},format={out_fmt}[v]",
                    film = self.film(0)
                ));
            }
            if !sound_graph.is_empty() {
                graph.push(sound_graph);
            }

            if !graph.is_empty() {
                cmd.args(["-filter_complex", &graph.join("; ")]);
                let picture = if self.video_filters.is_empty() {
                    "0:v?"
                } else {
                    "[v]"
                };
                cmd.args(["-map", picture]).args(sound);
            } else if !self.video_only && !self.sound_tracks.is_empty() {
                cmd.args(map_film(self.film(0))).args(sound);
            }

            // Drop audio entirely for video-only outputs (also covers the
            // no-filter case, where ffmpeg would otherwise map audio by default).
            if self.video_only {
                cmd.arg("-an");
            }
        }

        self.add_encoders(&mut cmd);

        // Output file (passed as an OsStr to support non-UTF-8 paths)
        cmd.arg(&self.output);

        cmd
    }

    /// Add the options that say how the output is encoded.
    fn add_encoders(&self, cmd: &mut Command) {
        // Video codec, with the pixel format pinned at the encoder too. The
        // `format=` filter only rides along when there is a filter chain to carry
        // it, so a filter-free encode (e.g. `--codec h265` with no adjustments,
        // or the `archive` preset) would otherwise inherit the source's depth and
        // emit Main from an 8-bit source instead of Main 10.
        if let Some(ref codec) = self.video_codec {
            cmd.args(["-c:v", codec]);
            cmd.args(["-pix_fmt", self.output_pixel_format()]);
            // x265 defaults to open GOPs: every keyframe after the first is a
            // CRA whose leading frames reference the previous GOP. YouTube cuts
            // uploads at keyframes and transcodes the pieces separately, and on
            // open-GOP HEVC it drops a piece's first GOP and shows the next one
            // twice. Closed GOPs make every keyframe an IDR.
            if codec == "libx265" {
                cmd.args(["-flags", "+cgop"]);
            }
            if codec.contains("x265") || codec.contains("hevc") {
                cmd.args(hevc_tag(&self.output));
            }
        }

        // Audio codec
        if let Some(ref codec) = self.audio_codec {
            cmd.args(["-c:a", codec]);
        }

        match self.rate {
            Some(RateControl::Crf(crf)) => {
                cmd.args(["-crf", &crf.to_string()]);
            }
            Some(RateControl::Bitrate(mbps)) => {
                cmd.args(["-b:v", &format!("{mbps}M")]);
            }
            None => {}
        }

        if let Some(ref preset) = self.preset {
            cmd.args(["-preset", preset]);
        }

        // Thread count
        if let Some(threads) = self.threads {
            cmd.args(["-threads", &threads.to_string()]);
        }

        // Metadata preservation
        for arg in &self.metadata_args {
            cmd.arg(arg);
        }

        // Extra arguments
        for arg in &self.extra_args {
            cmd.arg(arg);
        }
    }

    /// Whether the sound is why this command failed with `error` (see
    /// [`fails_for_sound`]). The test has a moment of black as the picture, but all
    /// of the sound.
    pub(crate) fn sound_is_to_blame(&self, error: &anyhow::Error) -> bool {
        fails_for_sound(error, &self.output, |sound, output| {
            Ok(self.black(sound, output))
        })
    }

    /// This command with a moment of black as the picture.
    fn black(&self, sound: bool, output: &Path) -> Command {
        let mut command = tool("ffmpeg");
        if let Some(dir) = &self.working_dir {
            command.current_dir(dir);
        }
        command.arg("-y").args(PROGRESS);
        // The options of the output can refer to them, with sound or without.
        for input in &self.inputs {
            command.arg("-i").arg(input);
        }

        let size = self.concat_normalize.as_ref();
        let size = size.map_or(String::new(), |(w, h, fps)| format!(":s={w}x{h}:r={fps}"));
        // Half a second after the change of speed, or more.
        let length = 0.5 * self.speed.max(1.0);
        let mut picture = vec![format!("color=black:d={length}{size}")];
        picture.extend_from_slice(&self.video_filters);
        let mut graph = format!(
            "{picture},format={format}[v]",
            picture = picture.join(","),
            format = self.output_pixel_format()
        );
        let mut maps = Vec::new();
        if sound && self.concat_normalize.is_none() {
            let (filters, options) = self.sound();
            if !filters.is_empty() {
                graph.push_str(&format!(";{filters}"));
            }
            maps = options;
        } else if sound {
            let mut parts = String::new();
            for (i, clip) in self.concat_audio.iter().enumerate() {
                graph.push_str(&format!(";{sound}[a{i}]", sound = clip.stitched(i)));
                parts.push_str(&format!("[a{i}]"));
            }
            let n = self.concat_audio.len();
            graph.push_str(&format!(";{parts}concat=n={n}:v=0:a=1"));
            for filter in &self.audio_filters {
                graph.push_str(&format!(",{filter}"));
            }
            graph.push_str("[a]");
            maps.extend(["-map", "[a]"].map(String::from));
        }
        command.args(["-filter_complex", &graph, "-map", "[v]"]);
        command.args(maps);
        self.add_encoders(&mut command);
        // The encoder can hold back the short picture until much of the sound is
        // written. FLV then refuses pictures that begin before zero, as those of a
        // stream with B-frames do.
        command.args(["-bf", "0"]).arg(output);
        command
    }

    /// Execute the FFmpeg command with progress tracking.
    ///
    /// The callback gets how much of the output is written, in percent of its
    /// length, and a text that says the same. The length is that of
    /// [`total_duration`](Self::total_duration), else that of the first input, or
    /// of all if they are stitched, by the speed; options such as `-t` do not
    /// count. The percentage only rises, and reaches 100 when FFmpeg has
    /// succeeded, and only then. While the length is unknown it is 0, and the
    /// text tells the seconds that are written.
    ///
    /// The calls come from another thread, about two a second, and the last one
    /// before this returns. FFmpeg does not wait for them: a slow callback
    /// misses values, and after a panic there are no more calls.
    ///
    /// The error of a failed run ends with the last messages of FFmpeg.
    pub fn execute<F>(&self, progress_callback: F) -> Result<()>
    where
        F: Fn(f64, String) + Send + 'static,
    {
        let mut cmd = self.command(&[&PROGRESS[..], &NOT_EMPTY].concat());
        log::info!("Executing FFmpeg command: {cmd:?}");
        let length = match self.total_duration {
            Some(total) if total > 0.0 => Length::Seconds(total),
            _ => Length::Inputs {
                count: self
                    .concat_normalize
                    .as_ref()
                    .map_or(1, |_| self.inputs.len()),
                speed: self.speed,
            },
        };
        follow(&mut cmd, length, progress_callback)
    }
}

/// Whether `path`'s extension is an MP4/MOV-family container, where `-movflags`
/// (`use_metadata_tags`, `+faststart`) applies. Other containers (MKV, WebM)
/// reject those flags.
pub fn is_mp4_family(path: &Path) -> bool {
    has_extension(path, &["mp4", "mov", "m4v"])
}

fn has_extension(path: &Path, extensions: &[&str]) -> bool {
    path.extension().is_some_and(|extension| {
        extensions
            .iter()
            .any(|known| extension.eq_ignore_ascii_case(known))
    })
}

/// Check if FFmpeg is available and return version info
pub fn check_ffmpeg() -> Result<String> {
    let output = tool("ffmpeg")
        .arg("-version")
        .stderr(Stdio::null())
        .output()
        .context("FFmpeg not found. Please install FFmpeg.")?;

    // "ffmpeg version 9.1 Copyright (c) ..."
    let banner = String::from_utf8_lossy(&output.stdout);
    let version = banner
        .strip_prefix("ffmpeg version ")
        .and_then(|rest| rest.split_whitespace().next());
    Ok(version.unwrap_or("unknown").to_string())
}

/// Make a path absolute (without requiring it to exist), falling back to the
/// path as-is. Lets us change ffmpeg's working directory for the LUT/vidstab
/// path tricks without redirecting relative input/output paths,
/// and keeps `12:30.mp4` from being read as a URL with protocol `12`.
pub(crate) fn absolutize(path: &Path) -> PathBuf {
    std::path::absolute(path).unwrap_or_else(|_| path.to_path_buf())
}

/// Get video metadata using ffprobe. The picture is that of the film: the first
/// video stream that is not a cover picture, or the cover if there is no other.
pub fn get_video_info(path: impl AsRef<Path>) -> Result<VideoInfo> {
    Ok(probe(path.as_ref())?.info)
}

/// What a clip is, and which of its streams is the film.
pub(crate) struct Probe {
    pub info: VideoInfo,
    /// The film as a stream specifier within the file: its index, or `v` in a
    /// file without pictures.
    pub film: String,
    /// The base rate of the film (`r_frame_rate`), such as `30000/1001`.
    pub base_rate: Option<String>,
    /// Its average rate (`avg_frame_rate`).
    pub average_rate: Option<String>,
    pub sound_tracks: usize,
    pub is_hevc: bool,
    /// The global metadata, for files that are made of the clip: an intermediate one
    /// loses some, such as the recording date.
    pub metadata: String,
    /// The tracks that can be used, and where the head of the file says that each of
    /// them ends. `None` is the whole file. Empty if the format does not say.
    pub ends: Vec<(Option<String>, f64)>,
    /// Whether there is one picture, and nothing that FFmpeg would keep besides it
    /// and sound, such as subtitles.
    pub is_simple: bool,
}

impl Probe {
    /// Fail if the end of this clip is missing, for example because it was not copied
    /// to the end. FFmpeg would take what is there, and call that a success.
    pub(crate) fn ensure_whole(&self, file: &Path) -> Result<()> {
        /// Seconds. The last packet may be a little off.
        const TOLERANCE: f64 = 1.0;
        for (stream, end) in &self.ends {
            // Up to 5.1, `ffprobe` reads nothing if the interval has no end.
            let interval = format!("{}%{}", (end - 5.0).max(0.0), end + 1000.0);
            let mut command = tool("ffprobe");
            command.args(["-v", "error", "-of", "csv=p=0"]);
            command.args(["-show_entries", "packet=pts_time,duration_time"]);
            command.args(["-read_intervals", &interval]);
            if let Some(stream) = stream {
                command.args(["-select_streams", stream]);
            }
            let output = capture(command.arg(absolutize(file)))?;
            let messages = String::from_utf8_lossy(&output.stderr);
            let path = file.display();
            if output.status.success() {
                log::debug!("The end of {path}: {messages}");
            } else {
                log::warn!("Could not read all of the end of {path}: {messages}");
            }
            let found = String::from_utf8_lossy(&output.stdout)
                .lines()
                .filter_map(|line| packet_span(line, 0.0))
                .fold(0.0, |found: f64, (_, end)| found.max(end));
            // In a Matroska file the last picture can stand still for long without a
            // word on it, but FFmpeg always notices if such a file is cut.
            let is_cut = messages.contains("] File ended prematurely")
                || messages.contains(": partial file")
                || output.status.success()
                    && stream.is_some()
                    && found < end - TOLERANCE
                    && !is_fragmented(file).unwrap_or(false);
            ensure!(
                !is_cut,
                "The end of {path} is missing: it should last {end:.1} s. Was it copied completely? To use what is there, first make a new file of it, with: ffmpeg -i CLIP -c copy NEW_CLIP"
            );
        }
        Ok(())
    }
}

pub(crate) fn probe(path: &Path) -> Result<Probe> {
    let json = probe_json(path, &["-show_format"])?;
    let film = film_of(&json);
    let audio = streams(&json, "audio").next();

    let size = |key| film.and_then(|s| u32::try_from(s[key].as_u64()?).ok());
    let tag = |key| film.and_then(|s| Some(s[key].as_str()?.to_string()));
    let rate = |key| tag(key).filter(|rate| rate_value(rate).is_some());
    let base_rate = rate("r_frame_rate");
    let format = &json["format"];
    let format_name = format["format_name"].as_str().unwrap_or_default();
    let end = |part: &Value| {
        let start = seconds(&part["start_time"]).unwrap_or(0.0);
        Some(start + stream_duration(part)?)
    };
    let ends = if format_name.contains("mp4") {
        streams(&json, "video")
            .filter(|stream| stream["disposition"]["attached_pic"] != 1)
            .chain(streams(&json, "audio"))
            .filter_map(|stream| Some((Some(stream["index"].to_string()), end(stream)?)))
            .collect()
    } else if format_name.contains("matroska") {
        end(format).map(|end| (None, end)).into_iter().collect()
    } else {
        Vec::new()
    };
    let rotation = film
        .and_then(|s| s["side_data_list"].as_array())
        .and_then(|list| list.iter().find_map(|data| data["rotation"].as_i64()));

    Ok(Probe {
        info: VideoInfo {
            duration: seconds(&format["duration"]).unwrap_or(0.0),
            width: size("width").unwrap_or(0),
            height: size("height").unwrap_or(0),
            fps: base_rate.as_deref().and_then(rate_value).unwrap_or(0.0),
            rotation: rotation.and_then(|r| r.try_into().ok()).unwrap_or(0),
            has_audio: audio.is_some(),
            video_start: film.and_then(|s| seconds(&s["start_time"])),
            video_duration: film.and_then(stream_duration),
            audio_start: audio.and_then(|s| seconds(&s["start_time"])),
            audio_duration: audio.and_then(stream_duration),
            color_space: tag("color_space"),
            color_range: tag("color_range"),
        },
        film: film
            .and_then(|s| s["index"].as_u64())
            .map_or("v".to_string(), |index| index.to_string()),
        base_rate,
        average_rate: rate("avg_frame_rate"),
        sound_tracks: streams(&json, "audio").count(),
        is_hevc: film.is_some_and(|s| s["codec_name"] == "hevc"),
        metadata: metadata_text(&format["tags"]),
        ends,
        is_simple: streams(&json, "video").count() == 1
            && streams(&json, "subtitle").next().is_none(),
    })
}

/// The streams of a file as `ffprobe` sees them, and what `options` add.
fn probe_json(path: &Path, options: &[&str]) -> Result<Value> {
    let output = capture(
        tool("ffprobe")
            .args(["-v", "error", "-of", "json", "-show_streams"])
            .args(options)
            .arg(absolutize(path)),
    )
    .context("Failed to run ffprobe")?;
    // Do not go on with zeros for a missing or damaged file.
    ensure!(
        output.status.success(),
        "ffprobe failed for {path} ({status}): {stderr}",
        path = path.display(),
        status = output.status,
        stderr = String::from_utf8_lossy(&output.stderr).trim()
    );
    serde_json::from_slice(&output.stdout)
        .with_context(|| format!("Invalid probe metadata for {path}", path = path.display()))
}

fn streams<'a>(json: &'a Value, kind: &'a str) -> impl Iterator<Item = &'a Value> {
    let streams = json["streams"].as_array().into_iter().flatten();
    streams.filter(move |stream| stream["codec_type"] == kind)
}

/// The film: the first video stream that is not a cover picture, which FFmpeg
/// calls an attached one. A file with nothing else has that as its film.
fn film_of(json: &Value) -> Option<&Value> {
    streams(json, "video")
        .find(|stream| stream["disposition"]["attached_pic"] != 1)
        .or_else(|| streams(json, "video").next())
}

/// Count the packets of the film, which reads the whole file.
pub(crate) fn count_packets(path: &Path) -> Result<u64> {
    let json = probe_json(path, &["-select_streams", "v", "-count_packets"])?;
    film_of(&json)
        .and_then(|film| film["nb_read_packets"].as_str()?.parse().ok())
        .with_context(|| format!("No frames in {path}", path = path.display()))
}

/// The value of a frame rate as FFmpeg writes it (`30000/1001` or `29.97`), or
/// `None` if it is malformed or not positive: `fps=0` would be invalid.
pub(crate) fn rate_value(rate: &str) -> Option<f64> {
    let (num, den) = rate.split_once('/').unwrap_or((rate, "1"));
    let positive = |s: &str| s.trim().parse::<f64>().ok().filter(|&v| v > 0.0);
    Some(positive(num)? / positive(den)?).filter(|rate| rate.is_normal())
}

fn seconds(value: &Value) -> Option<f64> {
    value
        .as_str()?
        .parse::<f64>()
        .ok()
        .filter(|s| s.is_finite())
}

/// The length the container gives the stream. A Matroska `DURATION` tag does not
/// count: some programs write the length there, others the time of the end.
fn stream_duration(stream: &Value) -> Option<f64> {
    seconds(&stream["duration"]).filter(|&d| d > 0.0)
}

/// The options that choose the film (see [`Probe::film`]).
pub(crate) fn map_film(film: &str) -> Vec<String> {
    vec!["-map".to_string(), format!("0:{film}")]
}

/// The timestamp of the first picture that can be decoded. The start time of the
/// stream does not tell: a recording can begin between two keyframes. `stream`
/// are the options that choose the stream.
pub(crate) fn first_picture(path: &Path, stream: &[String]) -> Result<f64> {
    let mut options: Vec<_> = stream.iter().map(String::as_str).collect();
    options.extend(["-frames:v", "1", "-enc_time_base:v", "1:90000"]);
    first_timestamp(path, &options)
}

/// The timestamp of the first sound in a track. Fails if the first part of the
/// track cannot be decoded and converted for a stitch.
pub(crate) fn first_sound(path: &Path, track: usize) -> Result<f64> {
    let track = format!("0:a:{track}");
    let options = ["-map", &track, "-frames:a", "100", "-af", STITCH_AUDIO];
    first_timestamp(path, &options)
}

fn first_timestamp(path: &Path, options: &[&str]) -> Result<f64> {
    let output = capture(
        tool("ffmpeg")
            .args(["-v", "error", "-copyts", "-i"])
            .arg(absolutize(path))
            .args(options)
            .args(["-f", "framecrc", "-"]),
    )?;
    ensure_success(&output, || "it cannot be decoded".to_string())?;
    // "#tb 0: 1/90000", more such lines, then "0, DTS, PTS, ..." for each frame.
    let list = String::from_utf8_lossy(&output.stdout);
    let time_base = list.lines().find_map(|l| l.strip_prefix("#tb 0: 1/"));
    let frame = list.lines().find(|l| !l.starts_with('#'));
    let time_base: f64 = time_base.context("no time base")?.trim().parse()?;
    let pts = frame.and_then(|l| l.split(',').nth(2));
    let pts: f64 = pts.context("it is empty")?.trim().parse()?;
    Ok(pts / time_base)
}

/// Find the start and the length of the picture when the container provides no
/// stream duration. Read packet timestamps without decoding video.
pub(crate) fn video_span_from_packets(
    path: &Path,
    film: &str,
    frame_duration: f64,
) -> Result<(f64, f64)> {
    let output = capture(
        tool("ffprobe")
            .args([
                "-v",
                "error",
                "-select_streams",
                film,
                "-show_entries",
                "packet=pts_time,duration_time",
                "-of",
                "csv=p=0",
            ])
            .arg(absolutize(path)),
    )?;
    ensure_success(&output, || {
        format!(
            "Could not probe video packets for {path}: {stderr}",
            path = path.display(),
            stderr = String::from_utf8_lossy(&output.stderr).trim()
        )
    })?;
    let (first, end) = String::from_utf8_lossy(&output.stdout)
        .lines()
        .filter_map(|line| packet_span(line, frame_duration))
        .fold(
            (f64::INFINITY, f64::NEG_INFINITY),
            |(first, last), (start, end)| (first.min(start), last.max(end)),
        );
    let duration = end - first;
    ensure!(
        duration.is_finite() && duration > 0.0,
        "Could not determine the picture duration for {path}",
        path = path.display()
    );
    Ok((first, duration))
}

/// Start and end of a packet from a line with its time and its length, which
/// can be missing.
fn packet_span(line: &str, usual_length: f64) -> Option<(f64, f64)> {
    let mut fields = line
        .split(',')
        .map(|field| field.parse().ok().filter(|time: &f64| time.is_finite()));
    let start = fields.next()??;
    Some((start, start + fields.next()?.unwrap_or(usual_length)))
}

#[derive(Debug, Clone)]
pub struct VideoInfo {
    pub duration: f64,
    pub width: u32,
    pub height: u32,
    pub fps: f64,
    pub rotation: i32,
    pub has_audio: bool,
    /// First video stream start timestamp and duration, in seconds.
    pub video_start: Option<f64>,
    pub video_duration: Option<f64>,
    /// First audio stream start timestamp and duration, in seconds.
    pub audio_start: Option<f64>,
    pub audio_duration: Option<f64>,
    /// YUV matrix tag of the video stream (ffprobe `color_space`, e.g.
    /// `bt709`), if the source carries one.
    pub color_space: Option<String>,
    /// Colour range tag of the video stream (`tv` or `pc`), if present.
    pub color_range: Option<String>,
}

impl VideoInfo {
    pub(crate) fn audio_offset(&self) -> f64 {
        self.audio_start.unwrap_or(0.0) - self.video_start.unwrap_or(0.0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The real FFmpeg does not let a test choose where the cut falls.
    #[test]
    fn nonsense_in_a_damaged_file_is_not_followed() -> Result<()> {
        let file = tempfile::NamedTempFile::new()?;
        let found = |bytes: &[u8]| {
            std::fs::write(file.path(), bytes)?;
            is_fragmented(file.path())
        };
        assert!(found(b"\0\0\0\x0cfree----\0\0\0\x08moof")?);
        assert!(found(b"\0\0\0\x01free\0\0\0\0\0\0\0\x10\0\0\0\x08moof")?);
        // Parts that would be shorter than their own heads.
        assert!(!found(b"\0\0\0\x04free\0\0\0\x08moof")?);
        assert!(!found(b"\0\0\0\x04moof")?);
        // Or longer than the file.
        assert!(!found(b"\0\0\0\x20moof")?);
        assert!(!found(b"\0\0\0\x01moof\0\0\0\0\0\0\0\x20")?);
        assert!(!found(b"\0\0\0\x01free\0\0\0\0\0\0\0\x0f\0\0\0\x08moof")?);

        assert_eq!(packet_span("1.5,0.5", 0.1), Some((1.5, 2.0)));
        assert_eq!(packet_span("1.5,inf", 0.1), Some((1.5, 1.6)));
        assert_eq!(packet_span("nan,0.5", 0.1), None);
        Ok(())
    }

    #[test]
    fn kept_messages_go_on_with_a_whole_line() {
        for (left, kept) in [(0, "reason\n"), (1, "")] {
            let mut messages = Messages::default();
            messages.add(&[b'.'; Messages::HALF]);
            messages.add(b"left out\n");
            let rest = "x".repeat(Messages::HALF + left - "reason\n\n".len());
            messages.add(format!("reason\n{rest}\n").as_bytes());
            let text = String::from_utf8(messages.into_bytes()).unwrap();
            let (_, last) = text.split_once("bytes left out]\n").unwrap();
            assert_eq!(last, format!("{kept}{rest}\n"));
        }
    }

    /// Collect the built command's arguments as owned strings for inspection.
    fn args_of(cmd: &Command) -> Vec<String> {
        cmd.get_args()
            .map(|a| a.to_string_lossy().into_owned())
            .collect()
    }

    /// Extract the value passed to `-filter_complex`, if any.
    fn filter_complex(args: &[String]) -> Option<&String> {
        let idx = args.iter().position(|a| a == "-filter_complex")?;
        args.get(idx + 1)
    }

    fn has_pair(args: &[String], first: &str, second: &str) -> bool {
        args.windows(2).any(|w| w[0] == first && w[1] == second)
    }

    #[test]
    fn single_input_without_filters_has_no_filter_complex() {
        let args = args_of(&FFmpegCommand::new("in.mp4", "out.mp4").build());
        assert!(!args.iter().any(|a| a == "-filter_complex"));
        assert!(has_pair(&args, "-i", "in.mp4"));
    }

    #[test]
    fn single_input_with_lut_forces_yuv420p() -> Result<()> {
        let args = args_of(
            &FFmpegCommand::new("in.mp4", "out.mp4")
                .lut3d("grade.cube")
                .build(),
        );
        let fc = filter_complex(&args).context("expected -filter_complex")?;
        // The LUT runs in RGB; the chain must end in yuv420p for compatibility.
        assert_eq!(fc, "[0:v]lut3d=file='grade.cube',format=yuv420p[v]");
        assert!(has_pair(&args, "-map", "[v]"));
        Ok(())
    }

    #[test]
    fn concat_normalize_builds_join_graph() -> Result<()> {
        let inputs = vec![
            PathBuf::from("a.mp4"),
            PathBuf::from("b.mp4"),
            PathBuf::from("c.mp4"),
        ];
        let args = args_of(
            &FFmpegCommand::new_multi(inputs, "out.mp4")
                .lut3d("grade.cube")
                .concat_normalize(3840, 2160, "30")
                .build(),
        );

        // One -i per input.
        assert_eq!(args.iter().filter(|a| a.as_str() == "-i").count(), 3);

        let fc = filter_complex(&args).context("expected -filter_complex")?;
        for i in 0..3 {
            assert!(
                fc.contains(&format!(
                    "[{i}:v]scale=3840:2160:force_original_aspect_ratio=decrease"
                )),
                "missing normalize chain for input {i}: {fc}"
            );
        }
        // Each segment must be rebased to start at PTS 0 for the concat filter.
        assert!(fc.contains("setpts=PTS-STARTPTS[v0]"), "graph: {fc}");
        assert!(fc.contains("concat=n=3:v=1[cat]"), "graph: {fc}");
        assert!(
            fc.contains("[cat]lut3d=file='grade.cube',format=yuv420p[v]"),
            "graph: {fc}"
        );
        assert!(has_pair(&args, "-map", "[v]"));
        Ok(())
    }

    #[test]
    fn prores_codec_keeps_10bit_422_pixel_format() -> Result<()> {
        // ProRes does not support yuv420p; forcing it would degrade or fail.
        let args = args_of(
            &FFmpegCommand::new("in.mov", "out.mov")
                .video_codec("prores_ks")
                .lut3d("grade.cube")
                .build(),
        );
        let fc = filter_complex(&args).context("expected -filter_complex")?;
        assert!(fc.ends_with("format=yuv422p10le[v]"), "fc: {fc}");
        Ok(())
    }

    #[test]
    fn x265_keeps_10bit_pixel_format_but_other_hevc_encoders_do_not() -> Result<()> {
        // A 10-bit log source graded through a LUT bands in 8 bits; x265 reads
        // Main 10 off the pixel format. Hardware HEVC encoders must stay 8-bit.
        let fc_of = |codec: &str| -> Result<String> {
            let args = args_of(
                &FFmpegCommand::new("in.mp4", "out.mp4")
                    .video_codec(codec)
                    .lut3d("grade.cube")
                    .build(),
            );
            filter_complex(&args)
                .context("expected -filter_complex")
                .cloned()
        };
        let x265 = fc_of("libx265")?;
        assert!(x265.ends_with("format=yuv420p10le[v]"), "fc: {x265}");
        for eight_bit in ["libx264", "libvpx-vp9", "hevc_vaapi", "hevc_videotoolbox"] {
            let fc = fc_of(eight_bit)?;
            assert!(fc.ends_with("format=yuv420p[v]"), "{eight_bit} fc: {fc}");
        }
        Ok(())
    }

    #[test]
    fn x265_encodes_closed_gops_and_other_encoders_are_untouched() {
        // Open-GOP HEVC makes YouTube drop a GOP and repeat the next one at
        // each of its processing chunk boundaries.
        let args_for = |codec: &str| {
            args_of(
                &FFmpegCommand::new("in.mp4", "out.mp4")
                    .video_codec(codec)
                    .build(),
            )
        };
        let x265 = args_for("libx265");
        assert!(has_pair(&x265, "-flags", "+cgop"), "{x265:?}");
        for codec in ["libx264", "libvpx-vp9", "hevc_vaapi", "prores_ks"] {
            let args = args_for(codec);
            assert!(!args.iter().any(|a| a == "-flags"), "{codec}: {args:?}");
        }
    }

    #[test]
    fn filter_free_encode_still_pins_the_pixel_format() -> Result<()> {
        // No filters means no chain to carry `format=`, so the depth has to be
        // pinned at the encoder or an 8-bit source silently stays 8-bit.
        let args = args_of(
            &FFmpegCommand::new("in.mp4", "out.mp4")
                .video_codec("libx265")
                .build(),
        );
        assert!(
            filter_complex(&args).is_none(),
            "no filters should mean no filtergraph: {args:?}"
        );
        assert!(has_pair(&args, "-pix_fmt", "yuv420p10le"), "{args:?}");
        Ok(())
    }

    #[test]
    fn speed_up_with_output_fps_decimates_frames() -> Result<()> {
        // A 10x speed-up must retime via setpts AND resample to the target fps;
        // without the fps filter the output keeps every source frame at ~10x the
        // frame rate instead of becoming a shorter clip.
        let args = args_of(
            &FFmpegCommand::new("in.mp4", "out.mp4")
                .speed(10.0, false, Some("30"))
                .build(),
        );
        let fc = filter_complex(&args).context("expected -filter_complex")?;
        assert_eq!(fc, "[0:v]setpts=PTS/10,fps=30,format=yuv420p[v]");
        Ok(())
    }

    #[test]
    fn speed_factors_are_exact_not_rounded() -> Result<()> {
        // 1/6 rounded to 0.1667 stretches the timeline by 0.02%, so the fps
        // filter keeps a 2-frame step instead of 3 every ~5000 output frames.
        // Audio rounded the same way drifts out of sync.
        let args = args_of(
            &FFmpegCommand::new("in.mp4", "out.mp4")
                .speed(6.0, true, Some("60000/1001"))
                .build(),
        );
        let fc = filter_complex(&args).context("expected -filter_complex")?;
        assert!(fc.contains("[0:v]setpts=PTS/6,fps=60000/1001,"), "fc: {fc}");
        assert!(
            fc.contains("[0:a]atempo=2.0,atempo=2.0,atempo=1.5[a]"),
            "fc: {fc}"
        );

        let args = args_of(
            &FFmpegCommand::new("in.mp4", "out.mp4")
                .speed(4.0 / 3.0, true, None)
                .build(),
        );
        let fc = filter_complex(&args).context("expected -filter_complex")?;
        assert!(fc.contains("setpts=PTS/1.3333333333333333,"), "fc: {fc}");
        assert!(fc.contains("[0:a]atempo=1.3333333333333333[a]"), "fc: {fc}");
        Ok(())
    }

    #[test]
    fn speed_change_without_output_fps_keeps_raw_retimed_stream() -> Result<()> {
        // Back-compat: with no target fps only setpts is applied (no decimation).
        let args = args_of(
            &FFmpegCommand::new("in.mp4", "out.mp4")
                .speed(2.0, false, None)
                .build(),
        );
        let fc = filter_complex(&args).context("expected -filter_complex")?;
        assert_eq!(fc, "[0:v]setpts=PTS/2,format=yuv420p[v]");
        Ok(())
    }

    #[test]
    fn speed_resample_runs_before_a_lut() -> Result<()> {
        // The fps decimation must precede the LUT so the LUT only grades the
        // frames that survive the speed-up.
        let args = args_of(
            &FFmpegCommand::new("in.mp4", "out.mp4")
                .speed(10.0, false, Some("30"))
                .lut3d("grade.cube")
                .build(),
        );
        let fc = filter_complex(&args).context("expected -filter_complex")?;
        assert_eq!(
            fc,
            "[0:v]setpts=PTS/10,fps=30,lut3d=file='grade.cube',format=yuv420p[v]"
        );
        Ok(())
    }

    #[test]
    fn speed_up_retimes_audio_independently_of_video_fps() -> Result<()> {
        // Video gets setpts + fps; audio is pitch-corrected with chained atempo
        // (4x = 2.0 * 2.0) and is unaffected by the video frame-rate target.
        let args = args_of(
            &FFmpegCommand::new("in.mp4", "out.mp4")
                .speed(4.0, true, Some("30"))
                .build(),
        );
        let fc = filter_complex(&args).context("expected -filter_complex")?;
        assert!(
            fc.contains("[0:v]setpts=PTS/4,fps=30,format=yuv420p[v]"),
            "fc: {fc}"
        );
        assert!(fc.contains("[0:a]atempo=2.0,atempo=2[a]"), "fc: {fc}");
        Ok(())
    }

    #[test]
    fn unusable_speeds_are_ignored_instead_of_looping_forever() {
        for speed in [0.0, -1.0, f64::INFINITY, f64::NEG_INFINITY, f64::NAN] {
            let args = args_of(
                &FFmpegCommand::new("in.mp4", "out.mp4")
                    .speed(speed, true, None)
                    .build(),
            );
            assert_eq!(filter_complex(&args), None, "speed {speed}");
        }
    }

    #[test]
    fn dehaze_builds_blackpoint_contrast_vibrance_chain() -> Result<()> {
        // strength 0.5 -> black 0.05, contrast 1.075, sat 1.175, gamma 1.030,
        // vibrance 0.45. The black-point curve must come first (veil removal),
        // then eq, then vibrance.
        let args = args_of(&FFmpegCommand::new("in.mp4", "out.mp4").dehaze(0.5).build());
        let fc = filter_complex(&args).context("expected -filter_complex")?;
        assert_eq!(
            fc,
            "[0:v]curves=all='0.050/0 1/1',eq=contrast=1.075:saturation=1.175:gamma=1.030,vibrance=intensity=0.450,format=yuv420p[v]"
        );
        Ok(())
    }

    #[test]
    fn dehaze_clamps_strength_to_valid_range() -> Result<()> {
        // Strengths above 1.0 are clamped: otherwise the black point reaches/
        // exceeds 1.0 (a non-increasing curves point) and vibrance/saturation
        // leave their valid ranges, which FFmpeg rejects.
        let at_max = filter_complex(&args_of(
            &FFmpegCommand::new("in.mp4", "out.mp4").dehaze(1.0).build(),
        ))
        .context("expected -filter_complex")?
        .clone();
        let over_max = filter_complex(&args_of(
            &FFmpegCommand::new("in.mp4", "out.mp4").dehaze(10.0).build(),
        ))
        .context("expected -filter_complex")?
        .clone();
        assert_eq!(at_max, over_max);
        assert!(at_max.contains("curves=all='0.100/0 1/1'"), "fc: {at_max}");
        Ok(())
    }

    #[test]
    fn dehaze_treats_nan_as_zero() -> Result<()> {
        // `f32::clamp` preserves NaN, which would emit "NaN" into the filter
        // graph; NaN must degrade to a no-op (strength 0) instead.
        let nan = filter_complex(&args_of(
            &FFmpegCommand::new("in.mp4", "out.mp4")
                .dehaze(f32::NAN)
                .build(),
        ))
        .context("expected -filter_complex")?
        .clone();
        let zero = filter_complex(&args_of(
            &FFmpegCommand::new("in.mp4", "out.mp4").dehaze(0.0).build(),
        ))
        .context("expected -filter_complex")?
        .clone();
        assert_eq!(nan, zero);
        assert!(!nan.contains("NaN"), "fc must not contain NaN: {nan}");
        Ok(())
    }

    #[test]
    fn dehaze_runs_after_a_lut() -> Result<()> {
        // Dehaze grades the Rec.709 image, so it must follow the LUT.
        let args = args_of(
            &FFmpegCommand::new("in.mp4", "out.mp4")
                .lut3d("grade.cube")
                .dehaze(1.0)
                .build(),
        );
        let fc = filter_complex(&args).context("expected -filter_complex")?;
        assert!(
            fc.starts_with("[0:v]lut3d=file='grade.cube',curves=all="),
            "fc: {fc}"
        );
        assert!(fc.ends_with("format=yuv420p[v]"), "fc: {fc}");
        Ok(())
    }

    #[test]
    fn video_only_single_input_drops_audio() -> Result<()> {
        let args = args_of(
            &FFmpegCommand::new("in.mp4", "out.mp4")
                .video_filter("scale=100:100")
                .video_only()
                .build(),
        );
        // Video is mapped, audio is neither mapped nor passed through.
        assert!(has_pair(&args, "-map", "[v]"), "args: {args:?}");
        assert!(
            !has_pair(&args, "-map", "0:a?"),
            "must not map audio: {args:?}"
        );
        assert!(args.iter().any(|a| a == "-an"), "expected -an: {args:?}");
        Ok(())
    }

    #[test]
    fn scale_pad_is_the_first_filter() -> Result<()> {
        let args = args_of(
            &FFmpegCommand::new("in.mp4", "out.mp4")
                .scale_pad(3840, 2160, "30")
                .lut3d("grade.cube")
                .build(),
        );
        let fc = filter_complex(&args).context("expected -filter_complex")?;
        assert!(
            fc.starts_with(
                "[0:v]scale=3840:2160:force_original_aspect_ratio=decrease,\
                 pad=3840:2160:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=30,lut3d=file='grade.cube'"
            ),
            "fc: {fc}"
        );
        Ok(())
    }

    #[test]
    fn disable_autorotate_emits_noautorotate_before_each_input() {
        let args = args_of(
            &FFmpegCommand::new_multi(
                vec![PathBuf::from("a.mp4"), PathBuf::from("b.mp4")],
                "out.mp4",
            )
            .disable_autorotate()
            .build(),
        );
        // -noautorotate is an input option, so it must immediately precede each -i.
        let i_positions: Vec<usize> = args
            .iter()
            .enumerate()
            .filter(|(_, a)| a.as_str() == "-i")
            .map(|(i, _)| i)
            .collect();
        assert_eq!(i_positions.len(), 2, "args: {args:?}");
        for p in i_positions {
            assert!(p > 0 && args[p - 1] == "-noautorotate", "args: {args:?}");
        }
    }

    #[test]
    fn preserve_metadata_movflags_only_for_mp4_family() {
        let mp4 = args_of(
            &FFmpegCommand::new("in.mp4", "out.mp4")
                .preserve_metadata()
                .build(),
        );
        assert!(has_pair(&mp4, "-movflags", "use_metadata_tags"), "{mp4:?}");
        let mkv = args_of(
            &FFmpegCommand::new("in.mp4", "out.mkv")
                .preserve_metadata()
                .build(),
        );
        assert!(
            !mkv.iter().any(|a| a == "-movflags"),
            "mkv must not get -movflags: {mkv:?}"
        );
        assert!(has_pair(&mkv, "-map_metadata", "0"), "{mkv:?}");
    }

    #[test]
    fn is_mp4_family_matches_mp4_mov_m4v_only() {
        for ok in ["a.mp4", "a.MOV", "clip.m4v"] {
            assert!(is_mp4_family(Path::new(ok)), "{ok}");
        }
        for no in ["a.mkv", "a.webm", "a.avi", "noext"] {
            assert!(!is_mp4_family(Path::new(no)), "{no}");
        }
    }

    #[test]
    fn concat_normalize_without_filters_still_outputs_yuv420p() -> Result<()> {
        let inputs = vec![PathBuf::from("a.mp4"), PathBuf::from("b.mp4")];
        let args = args_of(
            &FFmpegCommand::new_multi(inputs, "out.mp4")
                .concat_normalize(1920, 1080, "30")
                .build(),
        );
        let fc = filter_complex(&args).context("expected -filter_complex")?;
        assert!(
            fc.contains("concat=n=2:v=1[cat];[cat]format=yuv420p[v]"),
            "graph: {fc}"
        );
        Ok(())
    }
}
