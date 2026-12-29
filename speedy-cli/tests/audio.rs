use std::path::Path;
use std::process::Command;

use anyhow::{Context, Result, ensure};

const FPS: usize = 60;
const RATE: usize = 48_000;

fn output(dir: &Path, program: &str, args: &[&str]) -> Result<Vec<u8>> {
    let run = Command::new(program)
        .current_dir(dir)
        // On a busy machine the threads of vid.stab mostly wait for each other.
        .env("OMP_NUM_THREADS", "1")
        .args(args)
        .output()?;
    ensure!(
        run.status.success(),
        "{program} {args:?}: {stderr}",
        stderr = String::from_utf8_lossy(&run.stderr)
    );
    Ok(run.stdout)
}

fn onsets(active: impl Iterator<Item = bool>, interval: f64) -> Vec<f64> {
    let mut previous = false;
    active
        .enumerate()
        .filter_map(|(index, active)| {
            let was_active = std::mem::replace(&mut previous, active);
            (active && !was_active).then_some(index as f64 * interval)
        })
        .collect()
}

fn clip(dir: &Path, name: &str, flash: f64, audio: &[&str]) -> Result<()> {
    let picture = format!(
        "color=black:s=96x64:r={FPS}:d=2,drawbox=c=white:t=fill:enable='between(t,{flash},{end})'",
        end = flash + 0.2
    );
    let mut args = vec![
        "-v",
        "error",
        "-itsoffset",
        "0.25",
        "-f",
        "lavfi",
        "-i",
        &picture,
    ];
    args.extend_from_slice(audio);
    if !audio.is_empty() {
        // Put audio first so the probe has to select timing by stream type.
        args.extend_from_slice(&["-map", "1:a", "-map", "0:v"]);
    }
    args.extend_from_slice(&[
        // Before 7.0 FFmpeg would fill the time before the first picture.
        "-fps_mode",
        "passthrough",
        "-c:v",
        "libx264",
        "-threads:v",
        "1",
        "-c:a",
        "pcm_s16le",
        name,
    ]);
    output(dir, "ffmpeg", &args)?;
    Ok(())
}

fn flashes(dir: &Path, name: &str) -> Result<Vec<f64>> {
    // The filter repeats or drops frames, so that their index gives their time.
    let by_time = format!("fps={FPS}:start_time=0,scale=2:2,format=gray");
    let frames = output(
        dir,
        "ffmpeg",
        &[
            "-v",
            "error",
            "-copyts",
            "-i",
            name,
            "-an",
            "-vf",
            &by_time,
            "-threads:v",
            "1",
            "-f",
            "rawvideo",
            "-",
        ],
    )?;
    let bright = frames.as_chunks::<4>().0.iter().map(|frame| frame[0] > 140);
    Ok(onsets(bright, 1.0 / FPS as f64))
}

fn samples(dir: &Path, name: &str) -> Result<Vec<i16>> {
    let bytes = output(
        dir,
        "ffmpeg",
        &[
            "-v",
            "error",
            "-copyts",
            "-i",
            name,
            "-vn",
            "-af",
            "aresample=async=1:first_pts=0",
            "-ac",
            "1",
            "-ar",
            "48000",
            "-f",
            "s16le",
            "-",
        ],
    )?;
    Ok(bytes
        .as_chunks::<2>()
        .0
        .iter()
        .copied()
        .map(i16::from_le_bytes)
        .collect())
}

fn assert_sync(picture: &[f64], sound: &[i16], expected: usize) {
    const WINDOW: usize = RATE / 200;
    let loud = sound
        .as_chunks::<WINDOW>()
        .0
        .iter()
        .map(|window| window.iter().any(|sample| sample.unsigned_abs() > 1000));
    let tones = onsets(loud, WINDOW as f64 / RATE as f64);
    assert_eq!(
        picture.len(),
        expected,
        "flashes: {picture:?}; tones: {tones:?}"
    );
    assert_eq!(
        tones.len(),
        expected,
        "flashes: {picture:?}; tones: {tones:?}"
    );
    for (flash, tone) in picture.iter().zip(tones) {
        assert!(
            (flash - tone).abs() <= 0.05,
            "flash at {flash}s, tone at {tone}s"
        );
    }
}

/// Its sound starts with the tone, 0.8 s after the picture.
const LATE: &str = "-itsoffset 1.05 -f lavfi -i sine=f=600:d=0.5";

#[test]
fn single_clip_retimes_late_audio_with_its_picture() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    clip(dir, "late.mov", 0.8, &words(LATE))?;
    let source = speedy_core::get_video_info(dir.join("late.mov"))?;
    assert_eq!(
        (
            source.video_start,
            source.video_duration,
            source.audio_start,
            source.audio_duration
        ),
        (Some(0.25), Some(2.0), Some(1.05), Some(0.5))
    );
    encode(dir, &["late.mov"], &["--speed", "2"])?;
    assert_sync(&flashes(dir, "out.mp4")?, &samples(dir, "out.mp4")?, 1);
    Ok(())
}

fn assert_stabilized_sync(audio: &str, routes: &[&str]) -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    clip(dir, "in.mov", 0.8, &words(audio))?;
    for route in routes {
        encode(dir, &["in.mov"], &words(route))?;
        assert_eq!(audio_tracks(dir, "out.mp4")?, "44100,1", "{route}");
        assert_sync(&flashes(dir, "out.mp4")?, &samples(dir, "out.mp4")?, 1);
    }
    Ok(())
}

#[test]
fn stabilized_clip_keeps_late_sound_in_sync() -> Result<()> {
    assert_stabilized_sync(LATE, &["--stabilize", "--stabilize --speed 2"])
}

/// Its sound starts 0.25 s before the picture, but the tone comes with the flash.
#[test]
fn stabilized_clip_keeps_early_sound_in_sync() -> Result<()> {
    let early = "-f lavfi -i sine=f=600:d=0.5,adelay=1050";
    // The preset stabilizes by default.
    let routes = ["--stabilize --speed 2", "--preset gopro"];
    assert_stabilized_sync(early, &routes)
}

#[test]
fn slow_sound_starts_with_its_picture() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    // The tone starts with the flash and ends with the picture.
    let tone = "-itsoffset 1.05 -f lavfi -i sine=f=600:d=1.2";
    clip(dir, "in.mov", 0.8, &words(tone))?;
    for (inputs, route, tolerance) in [
        (&["in.mov"][..], "--speed 0.5", 0.025),
        (&["in.mov"], "--speed 0.25", 0.05),
        (&["in.mov"], "--speed 0.25 --stabilize", 0.05),
        (&["in.mov", "in.mov"], "--speed 0.25", 0.05),
        (&["in.mov", "in.mov"], "--speed 0.25 --stabilize", 0.05),
    ] {
        println!("{inputs:?} {route}");
        encode(dir, inputs, &words(route))?;
        let (picture, sound) = (flashes(dir, "out.mp4")?, samples(dir, "out.mp4")?);
        assert_eq!(picture.len(), inputs.len(), "{picture:?}");
        // Slowed down, a tone fades in. It counts from half its volume on.
        let peak = sound.iter().map(|sample| sample.unsigned_abs()).max();
        let half = peak.context("no sound")? / 2;
        for flash in picture {
            let from = ((flash - 0.5) * RATE as f64) as usize;
            let tone = sound[from..].iter().position(|s| s.unsigned_abs() > half);
            let late = tone.context("no tone")? as f64 / RATE as f64 - 0.5;
            assert!(
                late.abs() <= tolerance,
                "flash at {flash}s, tone {late}s later"
            );
        }
        let length = speedy_core::get_video_info(dir.join("out.mp4"))?.video_duration;
        let after = sound.len() as f64 / RATE as f64 - length.context("no length")?;
        assert!(after.abs() <= 0.04, "the sound ends {after}s later");
    }
    Ok(())
}

/// A phone in the dark takes fewer pictures, each of which is shown for longer.
/// Here that starts before the flash.
#[test]
fn stabilized_clip_keeps_a_changing_frame_rate() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    clip(dir, "even.mov", 0.8, &words(LATE))?;
    ffmpeg(
        dir,
        "-v error -copyts -i even.mov -map 0 -vf select=lt(t\\,0.7)+not(mod(n\\,3)) -fps_mode passthrough -c:v libx264 -c:a copy in.mov",
    )?;
    let frames = |name| -> Result<usize> {
        let list = format!("-v error -i {name} -an -c copy -f framemd5 -");
        let list = String::from_utf8(ffmpeg(dir, &list)?)?;
        Ok(list.lines().filter(|line| !line.starts_with('#')).count())
    };
    assert!(frames("in.mov")? < 2 * FPS * 3 / 4);
    encode(dir, &["in.mov"], &["--stabilize"])?;
    assert_eq!(frames("out.mp4")?, frames("in.mov")?);
    assert_sync(&flashes(dir, "out.mp4")?, &samples(dir, "out.mp4")?, 1);
    Ok(())
}

/// Sound and picture start together here, but 0.5 s later than another sound.
#[test]
fn single_clip_retimes_a_start_after_another_track() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    let tone = "-itsoffset 0.25 -f lavfi -i sine=f=600:d=0.5,adelay=800:all=1";
    clip(dir, "in.mov", 0.8, &words(tone))?;
    ffmpeg(
        dir,
        "-v error -itsoffset 0.5 -i in.mov -f lavfi -i anullsrc=r=48000:cl=mono:d=2 -map 0:a -map 1:a -map 0:v -c copy -c:a:1 pcm_s16le two.mov",
    )?;
    for speed in ["2", "0.5"] {
        encode(dir, &["two.mov"], &["--speed", speed])?;
        assert_sync(&flashes(dir, "out.mp4")?, &samples(dir, "out.mp4")?, 1);
    }
    Ok(())
}

#[test]
fn single_clip_keeps_all_its_sound_tracks() -> Result<()> {
    assert_tracks(&[
        ("two.mkv", "--speed 2", 2),
        ("two.mkv", "--speed 0.5", 2),
        ("two.mkv", "--contrast 1.1", 2),
        ("two.mkv", "--codec h264", 2),
        ("three.mkv", "--speed 2", 2),
        ("three.mkv", "--codec h264", 2),
        ("last.mkv", "--speed 2", 2),
        ("last.mkv", "--codec h264", 2),
        ("none.mkv", "--speed 2", 0),
        ("none.mkv", "--codec h264", 0),
    ])
}

#[test]
fn stabilized_clip_keeps_all_its_sound_tracks() -> Result<()> {
    assert_tracks(&[
        ("two.mkv", "--stabilize", 2),
        ("two.mkv", "--stabilize --speed 2", 2),
        ("three.mkv", "--stabilize", 2),
    ])
}

/// Two microphones, each with a start and a pitch of its own. `three.mkv` has one
/// more track after those, of a kind that FFmpeg does not know, `last.mkv` has it
/// before them, and `none.mkv` has no other.
fn assert_tracks(cases: &[(&str, &str, usize)]) -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    clip(dir, "in.mov", 0.8, &words(LATE))?;
    ffmpeg(
        dir,
        "-v error -copyts -i in.mov -itsoffset 0.5 -f lavfi -i sine=f=900:d=0.5,adelay=550 -map 0:v -map 0:a -map 1:a -c copy -c:a:1 pcm_s16le -metadata:s:a:0 language=eng -metadata:s:a:1 language=por two.mkv",
    )?;
    ffmpeg(
        dir,
        "-v error -copyts -i two.mkv -map 0 -map 0:a:0 -c copy -c:a:2 flac three.mkv",
    )?;
    for (name, maps) in [("last", "-map 0:a:0 -map 0:a"), ("none", "-map 0:a:0")] {
        let args = "-c copy -c:a:0 flac";
        ffmpeg(
            dir,
            &format!("-v error -copyts -i two.mkv -map 0:v {maps} {args} {name}.mkv"),
        )?;
    }
    for name in ["three.mkv", "last.mkv", "none.mkv"] {
        patch(dir, name, b"A_FLAC", b"A_NONE")?;
    }
    for &(input, route, tracks) in cases {
        println!("{input} {route}");
        encode(dir, &[input], &words(route))?;
        let picture = flashes(dir, "out.mp4")?;
        let kept = audio_tracks(dir, "out.mp4")?;
        assert_eq!(kept.lines().count(), tracks, "{kept}");
        for (track, language) in ["eng", "por"].iter().take(tracks).enumerate() {
            ffmpeg(
                dir,
                &format!(
                    "-v error -y -copyts -i out.mp4 -map 0:v -map 0:a:{track} -c copy one.mkv"
                ),
            )?;
            let sound = samples(dir, "one.mkv")?;
            assert_sync(&picture, &sound, 1);
            assert_pitch(&sound, picture[0], [600.0, 900.0][track]);
            let named =
                "-v error -show_entries stream_tags=language -of csv=p=0 -select_streams a one.mkv";
            let named = String::from_utf8(output(dir, "ffprobe", &words(named))?)?;
            assert!(tracks == 1 || named.contains(language), "{track}: {named}");
        }
    }
    Ok(())
}

#[test]
fn sound_tracks_that_are_left_out_are_named() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    clip(dir, "in.mov", 0.8, &words(LATE))?;
    std::fs::write(dir.join("in.srt"), "1\n00:00:00,100 --> 00:00:01,000\nHi\n")?;
    ffmpeg(
        dir,
        "-v error -i in.mov -i in.srt -map 0 -map 0:a -map 1 -c copy subtitles.mkv",
    )?;
    ffmpeg(
        dir,
        "-v error -i in.mov -f lavfi -i sine=d=20 -map 0 -map 1 -c:v copy -c:a aac -bsf:a:1 noise=amount=if(lt(n\\,110)\\,1e9\\,1) broken.mkv",
    )?;
    ffmpeg(
        dir,
        "-v error -i in.mov -map 0 -map 0:a -c copy -bsf:a:1 noise=drop=1 empty.mkv",
    )?;
    let fails = ffmpeg(dir, "-v quiet -i broken.mkv -map 0:a:1 -f null -").is_err();
    for (inputs, route, warning) in [
        // FFmpeg would lose the subtitles if it were told what to keep.
        (
            "subtitles.mkv",
            "--quality 23",
            "Only one of the 2 sound tracks",
        ),
        (
            "subtitles.mkv in.mov",
            "--quality 23",
            "Only the first sound track of each",
        ),
        // FFmpeg 6.1 just leaves that track out. Later ones fail, and speedy finds it.
        ("empty.mkv", "--speed 2", " sound track"),
        ("broken.mkv", "--speed 2", "Only one of the 2 sound tracks"),
        ("broken.mkv", "--stabilize", "Only sound track 1 is kept"),
    ] {
        let run = Command::new(env!("CARGO_BIN_EXE_speedy"))
            .current_dir(dir)
            .args(["-o", "out.mp4"])
            .args(words(route))
            .arg("-i")
            .args(words(inputs))
            .output()?;
        let log = String::from_utf8_lossy(&run.stderr);
        ensure!(run.status.success(), "{inputs} {route}: {log}");
        let left_out = fails || inputs != "broken.mkv";
        assert_eq!(log.contains(warning), left_out, "{inputs} {route}: {log}");
        let tracks = audio_tracks(dir, "out.mp4")?.lines().count();
        assert_eq!(tracks, 2 - usize::from(left_out), "{inputs} {route}: {log}");
        assert_eq!(flashes(dir, "out.mp4")?.len(), inputs.split(' ').count());
    }
    // A format without sound, and one without a picture. Then subtitles next to a
    // track that FFmpeg cannot decode, but would choose for its two channels.
    let speedy = |args: &str| -> Result<String> {
        let mut run = Command::new(env!("CARGO_BIN_EXE_speedy"));
        let run = run.current_dir(dir).args(words(args)).output()?;
        let log = String::from_utf8_lossy(&run.stderr).into_owned();
        ensure!(run.status.success(), "{args}: {log}");
        Ok(log)
    };
    ffmpeg(dir, "-v error -i in.mov -map 0 -map 0:a -c copy two.mkv")?;
    for (name, inputs) in [
        ("bad.mkv", "-i in.mov -map 0 -map 0:a"),
        ("text.mkv", "-i in.mov -i in.srt -map 0 -map 0:a -map 1"),
    ] {
        ffmpeg(
            dir,
            &format!("-v error {inputs} -c copy -c:a:1 flac -ac:a:1 2 {name}"),
        )?;
        patch(dir, name, b"A_FLAC", b"A_NONE")?;
    }
    for input in ["in.mov", "two.mkv", "bad.mkv"] {
        let log = speedy(&format!("-i {input} -o out.h264"))?;
        assert!(log.contains("WARN"), "{input}: {log}");
        speedy(&format!("-i {input} -o out.wav"))?;
        assert_eq!(audio_tracks(dir, "out.wav")?.lines().count(), 1, "{input}");
    }
    let log = speedy("-i text.mkv -o out.mkv")?;
    assert!(log.contains("Cannot use sound track 2"), "{log}");
    let kinds = "-v error -show_entries stream=codec_type -of csv=p=0 out.mkv";
    let kinds = String::from_utf8(output(dir, "ffprobe", &words(kinds))?)?;
    let kinds: Vec<_> = kinds.split_whitespace().collect();
    assert_eq!(kinds, ["video", "audio", "subtitle"], "{log}");
    Ok(())
}

#[test]
fn single_clip_retimes_sound_after_a_gap() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    ffmpeg(
        dir,
        "-v error -f lavfi -i color=black:s=96x64:r=60:d=2,drawbox=c=white:t=fill:enable=between(t\\,0.8\\,1) -f lavfi -i aevalsrc=sin(3770*t)*between(t\\,0.8\\,1.3):s=48000:d=2,aselect=not(between(t\\,0.2\\,0.6)) -c:v libx264 -c:a aac in.mp4",
    )?;
    encode(dir, &["in.mp4"], &["--speed", "2"])?;
    assert_sync(&flashes(dir, "out.mp4")?, &samples(dir, "out.mp4")?, 1);
    Ok(())
}

/// Without a filter FFmpeg takes the default picture, which is not the first here
/// and starts later.
#[test]
fn stabilized_clip_follows_the_picture_that_ffmpeg_takes() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    clip(dir, "in.mov", 0.8, &words(LATE))?;
    ffmpeg(
        dir,
        "-v error -copyts -i in.mov -f lavfi -i color=black:s=48x32:r=60:d=2 -map 1:v -map 0 -c copy -c:v:0 libx264 -disposition:v:0 0 -disposition:v:1 default two.mov",
    )?;
    encode(dir, &["two.mov"], &["--stabilize"])?;
    assert_sync(&flashes(dir, "out.mp4")?, &samples(dir, "out.mp4")?, 1);
    Ok(())
}

#[test]
fn single_clip_retimes_sound_that_leads_the_picture() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    clip(
        dir,
        "early.mov",
        0.8,
        &["-f", "lavfi", "-i", "sine=f=600:d=0.5"],
    )?;
    encode(dir, &["early.mov"], &["--speed", "2"])?;
    // The tone starts 0.25 s before the picture, whose flash comes after 0.8 s.
    let picture = flashes(dir, "out.mp4")?;
    let sound = samples(dir, "out.mp4")?;
    let tone = sound.iter().position(|s| s.unsigned_abs() > 1000);
    let tone = tone.context("no tone")? as f64 / RATE as f64;
    assert!(
        picture.len() == 1 && (picture[0] - tone - 0.525).abs() < 0.03,
        "flashes: {picture:?}; tone at {tone}s"
    );
    Ok(())
}

fn encode(dir: &Path, inputs: &[&str], extra: &[&str]) -> Result<()> {
    let mut args = vec!["-i"];
    args.extend_from_slice(inputs);
    args.extend_from_slice(&["-o", "out.mp4", "--threads", "1"]);
    args.extend_from_slice(extra);
    output(dir, env!("CARGO_BIN_EXE_speedy"), &args)?;
    Ok(())
}

fn audio_tracks(dir: &Path, name: &str) -> Result<String> {
    let track = output(
        dir,
        "ffprobe",
        &[
            "-v",
            "error",
            "-select_streams",
            "a",
            "-show_entries",
            "stream=sample_rate,channels",
            "-of",
            "csv=p=0",
            name,
        ],
    )?;
    // Before 9.1 ffprobe prints the streams of MPEG-TS twice, with a gap between.
    let tracks = String::from_utf8(track)?;
    let once = tracks.split("\n\n").next().unwrap_or_default();
    Ok(once.trim().to_string())
}

fn assert_quiet(sound: &[i16], from: f64, to: f64) {
    let region = &sound[(from * RATE as f64) as usize..(to * RATE as f64) as usize];
    assert!(
        region.iter().all(|sample| sample.unsigned_abs() < 200),
        "expected silence from {from}s to {to}s"
    );
}

fn assert_pitch(sound: &[i16], flash: f64, hz: f64) {
    let start = ((flash + 0.08) * RATE as f64) as usize;
    let crossings = sound[start..start + RATE / 10]
        .windows(2)
        .filter(|pair| pair[0] <= 0 && pair[1] > 0)
        .count();
    let measured = crossings as f64 * 10.0;
    assert!(
        (measured - hz).abs() < 30.0,
        "expected {hz} Hz, got {measured} Hz"
    );
}

#[test]
fn stitch_keeps_each_offset_and_sizes_sound_to_the_picture() -> Result<()> {
    assert_stitch(&[])
}

#[test]
fn stabilized_stitch_keeps_each_offset_and_sizes_sound_to_the_picture() -> Result<()> {
    assert_stitch(&["--stabilize"])
}

fn assert_stitch(route: &[&str]) -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    clip(
        dir,
        "long.mov",
        0.6,
        &[
            "-itsoffset",
            "0.85",
            "-f",
            "lavfi",
            "-i",
            "sine=f=600:r=44100:d=2.5",
        ],
    )?;
    output(
        dir,
        "ffmpeg",
        &[
            "-v", "error", "-copyts", "-i", "long.mov", "-c", "copy", "long.mkv",
        ],
    )?;
    // FFmpeg writes the end of the picture into this tag, MKVToolNix its length.
    patch(dir, "long.mkv", b"00:00:02.25", b"00:00:02.00")?;
    clip(dir, "silent.mov", 3.0, &[])?;
    clip(
        dir,
        "short.mov",
        0.9,
        &[
            "-itsoffset",
            "0.05",
            "-f",
            "lavfi",
            "-i",
            "sine=f=900:r=48000:d=0.6,adelay=1100",
            "-ac",
            "2",
        ],
    )?;

    for (speed, factor) in [("1", 1.0), ("2", 2.0)] {
        encode(
            dir,
            &["long.mkv", "silent.mov", "short.mov"],
            &[route, &["--speed", speed]].concat(),
        )?;
        assert_eq!(audio_tracks(dir, "out.mp4")?, "48000,2");
        let picture = flashes(dir, "out.mp4")?;
        let sound = samples(dir, "out.mp4")?;
        assert_sync(&picture, &sound, 2);
        for (flash, expected) in picture.iter().zip([0.6, 4.9]) {
            assert!(
                (flash - expected / factor).abs() < 0.035,
                "flashes: {picture:?}"
            );
        }
        let info = speedy_core::get_video_info(dir.join("out.mp4"))?;
        let picture_length = info.video_duration.unwrap_or_default();
        assert!(
            (picture_length - 6.0 / factor).abs() < 0.035,
            "video duration: {picture_length}"
        );
        assert!((sound.len() as f64 / RATE as f64 - picture_length).abs() <= 0.1);
        assert_quiet(&sound, 2.1 / factor, 3.9 / factor);
        assert_quiet(&sound, 5.65 / factor, 5.85 / factor);
        assert_pitch(&sound, picture[0], 600.0);
        // Up to the end of the picture.
        assert_pitch(&sound, 1.62 / factor, 600.0);
        assert_pitch(&sound, picture[1], 900.0);
    }
    Ok(())
}

/// Half a frame is left over of each clip, which rounding adds to its picture.
#[test]
fn stabilized_stitch_of_many_uneven_clips_does_not_drift() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    for frames in [5, 9] {
        ffmpeg(
            dir,
            &format!(
                "-v error -f lavfi -i color=black:s=96x64:r=30 -frames:v {frames} -c:v libx264 {frames}.mov"
            ),
        )?;
    }
    let tone = "-itsoffset 0.25 -f lavfi -i sine=f=600:d=0.5,adelay=800";
    clip(dir, "last.mov", 0.8, &words(tone))?;
    let mut inputs = ["5.mov", "9.mov"].repeat(6);
    inputs.push("last.mov");
    encode(dir, &inputs, &["--stabilize", "--speed", "2"])?;
    assert_sync(&flashes(dir, "out.mp4")?, &samples(dir, "out.mp4")?, 1);
    Ok(())
}

/// The packets and their time stamps are the same, so the frames are too.
#[test]
fn sound_leaves_the_stabilized_picture_as_it_is() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    let tone = "-itsoffset 0.25 -f lavfi -i sine=f=600:r=48000:d=0.5,adelay=800";
    clip(dir, "sound.mov", 0.8, &words(tone))?;
    ffmpeg(dir, "-v error -i sound.mov -an -c copy silent.mov")?;
    for (extension, codec) in [
        ("mp4", "h264"),
        ("mkv", "h264"),
        // It ends the picture with the sound.
        ("mxf", "prores"),
        // Before 9.1 ffprobe prints its frame count twice.
        ("ts", "h264"),
        // Its picture starts late, which it does not say.
        ("wmv", "h264"),
    ] {
        let mut packets = Vec::new();
        for (input, tracks) in [("sound.mov", "48000,1"), ("silent.mov", "")] {
            let out = format!("{input}.{extension}");
            let args = format!("-i {input} -o {out} --stabilize --threads 1 --codec {codec}");
            output(dir, env!("CARGO_BIN_EXE_speedy"), &words(&args))?;
            assert_eq!(audio_tracks(dir, &out)?, tracks, "{out}");
            let list = format!("-v error -copyts -i {out} -an -c copy -f framemd5 -");
            packets.push(String::from_utf8(ffmpeg(dir, &list)?)?);
        }
        let out = format!("sound.mov.{extension}");
        let (flash, sound) = (flashes(dir, &out)?, samples(dir, &out)?);
        assert_sync(&flash, &sound, 1);
        // B-frames can delay the picture by two frames, which is more than this.
        assert_quiet(&sound, 0.0, flash[0] - 0.02);
        assert_eq!(packets[0], packets[1], "{extension}");
        assert_eq!(
            packets[0].lines().filter(|l| !l.starts_with('#')).count(),
            2 * FPS
        );
    }
    Ok(())
}

#[test]
fn stitch_with_no_sound_has_no_audio_track() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    clip(dir, "silent.mov", 0.6, &[])?;
    encode(dir, &["silent.mov", "silent.mov"], &[])?;
    assert_eq!(audio_tracks(dir, "out.mp4")?, "");
    assert_eq!(flashes(dir, "out.mp4")?.len(), 2);
    Ok(())
}

#[test]
fn stitch_retimes_sound_even_when_the_first_clip_is_silent() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    clip(dir, "silent.mov", 3.0, &[])?;
    // The live container omits the stream end and overall duration.
    output(
        dir,
        "ffmpeg",
        &[
            "-v",
            "error",
            "-copyts",
            "-i",
            "silent.mov",
            "-c",
            "copy",
            "-live",
            "1",
            "silent.mkv",
        ],
    )?;
    clip(
        dir,
        "late.mov",
        0.8,
        &[
            "-itsoffset",
            "1.05",
            "-f",
            "lavfi",
            "-i",
            "sine=f=600:d=0.5",
        ],
    )?;

    let mut colors = vec![&["--output-color", "rec709"][..]];
    if speedy_core::ensure_ocio_filter().is_ok() {
        colors.push(&["--input-color", "dji-dlog", "--output-color", "hlg"]);
    } else {
        eprintln!("skipped HDR stitch: the OpenColorIO filter is unavailable");
    }
    for color in colors {
        let mut args = vec!["--speed", "2"];
        args.extend_from_slice(color);
        encode(dir, &["silent.mkv", "late.mov"], &args)?;
        assert_eq!(audio_tracks(dir, "out.mp4")?, "48000,2");
        let sound = samples(dir, "out.mp4")?;
        assert_sync(&flashes(dir, "out.mp4")?, &sound, 1);
        assert_quiet(&sound, 0.05, 0.95);
        if color.contains(&"hlg") {
            let info = speedy_core::get_video_info(dir.join("out.mp4"))?;
            assert_eq!(info.color_space.as_deref(), Some("bt2020nc"));
        }
    }
    Ok(())
}

fn words(line: &str) -> Vec<&str> {
    line.split(' ').collect()
}

fn ffmpeg(dir: &Path, args: &str) -> Result<Vec<u8>> {
    output(dir, "ffmpeg", &words(args))
}

fn patch(dir: &Path, name: &str, from: &[u8], to: &[u8]) -> Result<()> {
    let mut bytes = std::fs::read(dir.join(name))?;
    let at = bytes.windows(from.len()).position(|part| part == from);
    bytes[at.context("nothing to patch")?..][..to.len()].copy_from_slice(to);
    Ok(std::fs::write(dir.join(name), bytes)?)
}

/// Clips with sound that FFmpeg cannot use, and `good.mov`. Returns whether it
/// fails on `broken.mkv`: since 8.1 it does if most of a track is broken.
fn unusable(dir: &Path) -> Result<bool> {
    let tone = "-itsoffset 0.25 -f lavfi -i sine=f=600:d=0.5,adelay=800";
    clip(dir, "good.mov", 0.8, &words(tone))?;
    for args in [
        "-c copy -bsf:a noise=drop=1 empty.mkv",
        "-c:v copy -c:a flac unknown.mkv",
        "-c:v copy -an raw.h264",
        // Broken from the third second on, which only the encode can find out.
        "-vf tpad=stop_duration=10 -af apad=whole_dur=12 -c:a aac -bsf:a noise=amount='if(lt(n,110),1e9,1)' broken.mkv",
        "-itsoffset 2 -i good.mov -map 1:v -map 0:a -c copy over.mkv",
    ] {
        ffmpeg(dir, &format!("-v error -i good.mov {args}"))?;
    }
    patch(dir, "unknown.mkv", b"A_FLAC", b"A_NONE")?;
    Ok(ffmpeg(dir, "-v quiet -i broken.mkv -map 0:a -f null -").is_err())
}

/// None of these may stop a run, nor make it encode the picture again.
#[test]
fn stabilizing_goes_on_without_sound_it_cannot_use() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    let broken_tracks = if unusable(dir)? { "" } else { "44100,1" };
    for (input, out, tracks) in [
        ("empty.mkv", "out.mp4", ""),
        ("broken.mkv", "out.mp4", broken_tracks),
        // A format without sound.
        ("good.mov", "out.h264", ""),
    ] {
        let run = Command::new(env!("CARGO_BIN_EXE_speedy"))
            .current_dir(dir)
            .env("RUST_LOG", "info")
            .args(["-i", input, "-o", out, "--stabilize"])
            .output()?;
        let log = String::from_utf8_lossy(&run.stderr);
        ensure!(run.status.success(), "{input} to {out}: {log}");
        let warnings = usize::from(tracks.is_empty());
        assert_eq!(log.matches("WARN").count(), warnings, "{input}: {log}");
        // One for the intermediate, one for the output.
        assert_eq!(log.matches("Executing FFmpeg").count(), 2, "{log}");
        assert_eq!(audio_tracks(dir, out)?, tracks, "{input} to {out}");
        assert_eq!(flashes(dir, out)?.len(), 1, "{input} to {out}");
    }
    Ok(())
}

/// None of these may stop a stitch: it worked while stitches were silent.
#[test]
fn stitch_goes_on_without_sound_it_cannot_use() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    let fails = unusable(dir)?;
    let broken_tracks = if fails { "" } else { "48000,2" };

    for (first, out, tracks) in [
        ("empty.mkv", "out.mp4", "48000,2"),
        ("unknown.mkv", "out.mp4", "48000,2"),
        // Its sound is over before the picture starts.
        ("over.mkv", "out.mp4", "48000,2"),
        ("raw.h264", "out.mp4", ""),
        ("broken.mkv", "out.mp4", broken_tracks),
        // A format without sound.
        ("good.mov", "out.h264", ""),
    ] {
        let run = Command::new(env!("CARGO_BIN_EXE_speedy"))
            .current_dir(dir)
            .args(["-i", first, "good.mov", "-o", out])
            .output()?;
        let log = String::from_utf8_lossy(&run.stderr);
        ensure!(run.status.success(), "{first} to {out}: {log}");
        // Then the good part of the first clip is heard too.
        let both = first == "broken.mkv" && !fails;
        let warns = first != "over.mkv" && !both;
        assert_eq!(log.contains("WARN"), warns, "{first} to {out}: {log}");
        assert_eq!(audio_tracks(dir, out)?, tracks, "{first} to {out}");
        if !tracks.is_empty() {
            let flash = flashes(dir, out)?.split_off(usize::from(!both));
            assert_sync(&flash, &samples(dir, out)?, 1 + usize::from(both));
        }
    }
    Ok(())
}

/// A recording that was cut between two keyframes starts with pictures that
/// cannot be decoded, but its sound is complete.
#[test]
fn sound_stays_in_sync_when_the_first_pictures_are_unusable() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    let picture = "color=black:s=96x64:r=30:d=2,drawbox=c=white:t=fill:enable='between(t,1.4,1.6)'";
    let sound = "sine=f=600:d=0.5,adelay=1400,apad=whole_dur=2";
    ffmpeg(
        dir,
        &format!(
            "-v error -f lavfi -i {picture} -f lavfi -i {sound} -c:v libx264 -g 30 -sc_threshold 0 -threads:v 1 -c:a mp2 all.ts"
        ),
    )?;
    // Drop the first keyframe: the next one is a second later. The first packet
    // left is not the first to be shown.
    for rest in ["cut.ts", "-an silent.ts", "-bsf:a noise=drop=1 empty.mkv"] {
        ffmpeg(
            dir,
            &format!("-v error -copyts -i all.ts -c copy -bsf:v noise=drop='lt(n,5)' {rest}"),
        )?;
    }
    for (inputs, args) in [
        (&["cut.ts"][..], "--speed 2"),
        (&["cut.ts", "cut.ts"], "--speed 1"),
        (&["cut.ts"], "--stabilize"),
        (&["cut.ts", "cut.ts"], "--stabilize --speed 2"),
    ] {
        encode(dir, inputs, &words(args))?;
        let picture = flashes(dir, "out.mp4")?;
        assert_sync(&picture, &samples(dir, "out.mp4")?, inputs.len());
    }
    // It lasts one second too if it has no sound, or none that can be used.
    for first in ["silent.ts", "empty.mkv"] {
        encode(dir, &[first, "cut.ts"], &[])?;
        let flash = flashes(dir, "out.mp4")?.split_off(1);
        assert!((flash[0] - 1.4).abs() < 0.05, "{first}: {flash:?}");
        assert_sync(&flash, &samples(dir, "out.mp4")?, 1);
    }
    Ok(())
}
