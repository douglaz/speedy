//! An output has all of its clips in it, and says what they said about themselves.

use std::path::Path;
use std::process::Command;

use anyhow::{Result, ensure};
use tempfile::TempDir;

fn run(dir: &Path, program: &str, line: &str) -> Result<(bool, String)> {
    let run = Command::new(program)
        .current_dir(dir)
        // On a busy machine the threads of vid.stab mostly wait for each other.
        .env("OMP_NUM_THREADS", "1")
        .args(line.split_whitespace())
        .output()?;
    let text = [run.stdout, run.stderr].concat();
    Ok((
        run.status.success(),
        String::from_utf8_lossy(&text).into_owned(),
    ))
}

fn ffmpeg(dir: &Path, line: &str) -> Result<()> {
    let (done, log) = run(dir, "ffmpeg", &format!("-nostdin -v error -y {line}"))?;
    ensure!(done, "ffmpeg {line}: {log}");
    Ok(())
}

fn speedy(dir: &Path, line: &str) -> Result<(bool, String)> {
    run(
        dir,
        env!("CARGO_BIN_EXE_speedy"),
        &format!("{line} --threads 1"),
    )
}

fn entries(dir: &Path, entries: &str, file: &str) -> Result<String> {
    let line = format!("-v error -of default=nw=1 -show_entries {entries} {file}");
    let (done, found) = run(dir, "ffprobe", &line)?;
    ensure!(done, "ffprobe {line}: {found}");
    // Windows adds some to the ends of the lines.
    Ok(found.replace('\r', ""))
}

/// `a.mp4` and `a.mkv`, 8 seconds of picture and sound.
fn clips() -> Result<TempDir> {
    let dir = tempfile::tempdir()?;
    let source = "-f lavfi -i testsrc2=s=128x96:r=30:d=8 -f lavfi -i sine=d=8 -pix_fmt yuv420p";
    let line = "-c:v libx264 -preset ultrafast -g 30 -movflags +faststart a.mp4";
    ffmpeg(dir.path(), &format!("{source} {line}"))?;
    ffmpeg(dir.path(), "-i a.mp4 -c copy a.mkv")?;
    Ok(dir)
}

#[test]
fn a_clip_whose_end_is_missing_is_refused() -> Result<()> {
    let clips = clips()?;
    let dir = clips.path();
    for name in ["a.mp4", "a.mkv"] {
        let mut bytes = std::fs::read(dir.join(name))?;
        for percent in [75, 40] {
            bytes.truncate(bytes.len() * percent / 100);
            std::fs::write(dir.join(format!("cut-{name}")), &bytes)?;
            std::fs::write(dir.join("out.mp4"), "precious")?;
            for line in [
                format!("-i cut-{name} -o out.mp4"),
                format!("-i cut-{name} -o out.mp4 --stabilize"),
                format!("-i a.mp4 cut-{name} -o out.mp4 --speed 2"),
            ] {
                let (done, log) = speedy(dir, &line)?;
                assert!(!done, "{line}, {percent} %: {log}");
                let reason = format!("The end of cut-{name} is missing");
                assert!(log.contains(&reason), "{line}: {log}");
                assert_eq!(std::fs::read(dir.join("out.mp4"))?, b"precious");
            }
        }
        // What the message recommends.
        ffmpeg(dir, &format!("-i cut-{name} -c copy new-{name}"))?;
        let (done, log) = speedy(dir, &format!("-i new-{name} -o out.mp4"))?;
        assert!(done, "{log}");
    }
    Ok(())
}

/// The other tracks of a file say nothing about one that is cut.
#[test]
fn a_track_whose_end_is_missing_is_noticed_among_others() -> Result<()> {
    let clips = clips()?;
    let dir = clips.path();
    let text = "1\n00:00:00,000 --> 00:00:08,000\nstill here\n";
    std::fs::write(dir.join("text.srt"), text)?;
    ffmpeg(
        dir,
        "-t 2 -i a.mp4 -i a.mp4 -map 0:v -map 1:a -c copy -movflags +faststart sound.mp4",
    )?;
    ffmpeg(dir, "-i a.mp4 -i text.srt -map 0 -map 1 -c copy text.mkv")?;
    for name in ["sound.mp4", "text.mkv"] {
        let bytes = std::fs::read(dir.join(name))?;
        std::fs::write(dir.join(name), &bytes[..bytes.len() * 85 / 100])?;
        std::fs::write(dir.join("out.mp4"), "precious")?;
        let (done, log) = speedy(dir, &format!("-i {name} -o out.mp4"))?;
        assert!(!done, "{name}: {log}");
        assert!(log.contains("is missing"), "{name}: {log}");
        assert_eq!(std::fs::read(dir.join("out.mp4"))?, b"precious");
    }
    Ok(())
}

/// Clips that end a little differently, but completely.
#[test]
fn a_whole_clip_is_not_refused() -> Result<()> {
    let clips = clips()?;
    let dir = clips.path();
    ffmpeg(dir, "-i a.mp4 -frames:v 1 cover.png")?;
    for line in [
        // A part, cut out without a new encoding: with an edit list, or a late start.
        "-ss 2.3 -i a.mp4 -t 3.1 -c copy part.mp4",
        "-ss 2.3 -i a.mp4 -t 3.1 -c copy -copyts part.mkv",
        // The sound ends long before the picture, or after it.
        "-i a.mp4 -t 3 -i a.mp4 -map 0:v -map 1:a -c copy early.mp4",
        "-i a.mp4 -stream_loop 1 -i a.mp4 -map 0:v -map 1:a -c copy late.mkv",
        // The last picture stands still for a long time.
        "-i a.mp4 -an -vf select=lt(n\\,30)+eq(n\\,200) -fps_mode vfr -c:v libx264 still.mkv",
        "-i a.mp4 -an -vf select=lt(n\\,30)+eq(n\\,200) -fps_mode vfr -c:v libx264 still.mp4",
        "-i a.mp4 -c copy -movflags +frag_keyframe+empty_moov parts.mp4",
        "-i a.mp4 -c copy -timecode 01:00:00:00 time.mov",
        "-i a.mp4 -c copy a.ts",
        // Most versions of FFmpeg take this for 2 seconds longer than it is.
        "-i a.mp4 -vf fps=1 -g 5 -c:v libx264 -movflags +frag_keyframe+empty_moov+default_base_moof+global_sidx index.mp4",
        // Only sound, with a cover.
        "-i a.mp4 -i cover.png -map 0:a -map 1 -c copy -disposition:v attached_pic cover.m4a",
    ] {
        // FFmpeg 4.4 has no `-fps_mode`.
        let old = line.replace("-fps_mode", "-vsync");
        ffmpeg(dir, line).or_else(|_| ffmpeg(dir, &old))?;
        let name = line.rsplit(' ').next().unwrap_or_default();
        let (done, log) = speedy(dir, &format!("-i {name} -o out.mkv"))?;
        assert!(done, "{name}: {log}");
    }
    Ok(())
}

/// The disk or the network fails during the run, which FFmpeg takes for the end.
#[cfg(unix)]
#[test]
fn a_clip_that_cannot_be_read_to_its_end_is_a_failure() -> Result<()> {
    use std::os::unix::fs::PermissionsExt;
    let clips = clips()?;
    let dir = clips.path();
    let path = std::env::var("PATH")?;
    std::fs::create_dir(dir.join("bin"))?;
    let shim = dir.join("bin/ffmpeg");
    for message in [
        "[in#0/mov,mp4,m4a,3gp,3g2,mj2 @ 0x5581] Error during demuxing: Input/output error",
        "$PWD/a.mp4: Input/output error",
        // About another file.
        "$PWD/b.mp4: Input/output error",
    ] {
        let is_ours = !message.contains("b.mp4");
        let hook = format!("case \"$1\" in -y) echo \"{message}\" >&2;; esac");
        let script = format!("#!/bin/sh\n{hook}\nPATH='{path}'\nexec ffmpeg \"$@\"\n");
        std::fs::write(&shim, script)?;
        std::fs::set_permissions(&shim, PermissionsExt::from_mode(0o755))?;
        for route in ["-i a.mp4", "-i a.mp4 a.mp4", "-i a.mp4 --stabilize"] {
            std::fs::write(dir.join("out.mp4"), "precious")?;
            let run = Command::new(env!("CARGO_BIN_EXE_speedy"))
                .current_dir(dir)
                .env("PATH", format!("{}:{path}", dir.join("bin").display()))
                .args(route.split(' '))
                .args(["-o", "out.mp4"])
                .output()?;
            let log = String::from_utf8_lossy(&run.stderr);
            assert_ne!(run.status.success(), is_ours, "{route}, {message}: {log}");
            if !is_ours {
                continue;
            }
            let reason = message.replace("$PWD/", "");
            assert!(log.contains(&reason), "{route}: {log}");
            assert_eq!(std::fs::read(dir.join("out.mp4"))?, b"precious");
        }
    }
    Ok(())
}

#[test]
fn an_output_without_a_picture_is_a_failure() -> Result<()> {
    let clips = clips()?;
    let dir = clips.path();
    let run = |filter| {
        speedy_core::FFmpegCommand::new(dir.join("a.mp4"), dir.join("out.mp4"))
            .video_filter(filter)
            .video_only()
            .overwrite()
            .execute(|_, _| {})
    };
    run("null")?;
    let error = run("select=0").expect_err("an empty file is a success");
    let error = format!("{error:#}").to_lowercase();
    assert!(error.contains("empty"), "{error}");
    Ok(())
}

#[test]
fn an_output_keeps_the_recording_date_and_suits_apple_players() -> Result<()> {
    assert_tags(&["-i first.mp4", "-i first.mp4 other.mp4 --speed 2"])
}

#[test]
fn a_stabilized_clip_keeps_the_recording_date_and_suits_apple_players() -> Result<()> {
    assert_tags(&["-i first.mp4 --stabilize", "-i silent.mp4 --stabilize"])
}

#[test]
fn a_stabilized_stitch_keeps_the_recording_date_and_suits_apple_players() -> Result<()> {
    assert_tags(&[
        "-i silent.mp4 other.mp4 --stabilize",
        "-i first.mp4 other.mp4 --stabilize",
    ])
}

/// The date and the camera of an output are those of `first.mp4` or `silent.mp4`.
fn assert_tags(routes: &[&str]) -> Result<()> {
    let clips = clips()?;
    let dir = clips.path();
    for (name, year, sound) in [
        ("first.mp4", 2021, ""),
        ("silent.mp4", 2021, "-an"),
        ("other.mp4", 2022, ""),
    ] {
        let tags = format!(
            ";FFMETADATA1\ncreation_time={year}-05-04T03:02:01Z\ncamera=Tester{year}\ncomment=one\\\r\\\ntwo\\=2\n"
        );
        std::fs::write(dir.join("tags"), tags)?;
        // Both could swallow the tags after them.
        let odd = "-metadata [STREAM]a=b -metadata album=end\\";
        let line = format!("-i a.mp4 -i tags -map_metadata 1 {odd} -t 0.5 -c copy {sound}");
        ffmpeg(dir, &format!("{line} -movflags use_metadata_tags {name}"))?;
    }
    for route in routes {
        let (done, log) = speedy(dir, &format!("{route} -o out.mp4 --codec h265"))?;
        assert!(done, "{route}: {log}");
        let found = entries(dir, "format_tags:stream=codec_tag_string", "out.mp4")?;
        let date = "TAG:creation_time=2021-05-04T03:02:01";
        for wanted in [
            date,
            "TAG:camera=Tester2021",
            "TAG:comment=one\ntwo=2",
            "TAG:album=end\\\n",
            "TAG:[STREAM]a=b",
            "=hvc1",
        ] {
            assert!(found.contains(wanted), "{route}, {wanted}: {found}");
        }
    }
    Ok(())
}

/// Hours can pass between the first pass and the last one.
#[cfg(unix)]
#[test]
fn a_silent_clip_may_go_once_its_picture_is_read() -> Result<()> {
    use std::os::unix::fs::PermissionsExt;
    let clips = clips()?;
    let dir = clips.path();
    ffmpeg(dir, "-i a.mp4 -t 0.5 -an -c copy silent.mp4")?;
    let path = std::env::var("PATH")?;
    std::fs::create_dir(dir.join("bin"))?;
    let shim = dir.join("bin/ffmpeg");
    let hook = format!(
        "case \"$*\" in *vidstabdetect*) rm -f '{}';; esac",
        dir.join("silent.mp4").display()
    );
    let script = format!("#!/bin/sh\n{hook}\nPATH='{path}'\nexec ffmpeg \"$@\"\n");
    std::fs::write(&shim, script)?;
    std::fs::set_permissions(&shim, PermissionsExt::from_mode(0o755))?;
    let run = Command::new(env!("CARGO_BIN_EXE_speedy"))
        .current_dir(dir)
        .env("PATH", format!("{}:{path}", dir.join("bin").display()))
        .env("OMP_NUM_THREADS", "1")
        .args(["-i", "silent.mp4", "-o", "out.mp4", "--stabilize"])
        .output()?;
    let log = String::from_utf8_lossy(&run.stderr);
    assert!(run.status.success(), "{log}");
    assert!(!dir.join("silent.mp4").exists());
    Ok(())
}

/// For callers of the library: cameras add a track for the time of day.
#[test]
fn clips_with_a_time_code_can_be_joined() -> Result<()> {
    let clips = clips()?;
    let dir = clips.path();
    ffmpeg(dir, "-i a.mp4 -c copy -timecode 01:00:00:00 time.mov")?;
    let clip = dir.join("time.mov");
    speedy_core::stabilize::concat(&[clip.clone(), clip], &dir.join("out.mp4"))?;
    let found = entries(dir, "stream=codec_type", "out.mp4")?;
    assert!(
        found.contains("video") && found.contains("audio"),
        "{found}"
    );

    // FFmpeg takes the larger picture, which is not the first one.
    let pictures = "-i a.mp4 -map 0:v -map 0:v -s:v:0 64x48 -c:v:0 libx265 -c:v:1 copy";
    ffmpeg(
        dir,
        &format!("{pictures} -t 1 -disposition:v:1 default two.mkv"),
    )?;
    speedy_core::stabilize::concat(&[dir.join("two.mkv")], &dir.join("out.mp4"))?;
    Ok(())
}

#[test]
fn chapters_are_left_out_if_their_times_would_be_wrong() -> Result<()> {
    let clips = clips()?;
    let dir = clips.path();
    let chapter = |start, end| format!("[CHAPTER]\nTIMEBASE=1/1\nSTART={start}\nEND={end}\n");
    let list = format!(";FFMETADATA1\n{}{}", chapter(0, 1), chapter(1, 2));
    std::fs::write(dir.join("list"), list)?;
    ffmpeg(
        dir,
        "-i a.mp4 -i list -map 0 -map_chapters 1 -t 2 -c copy c.mp4",
    )?;
    for (route, count) in [
        ("", 2),
        ("--stabilize", 2),
        ("--speed 2", 0),
        ("--speed 2 --stabilize", 0),
    ] {
        let (done, log) = speedy(dir, &format!("-i c.mp4 -o out.mp4 {route}"))?;
        assert!(done, "{route}: {log}");
        let found = entries(dir, "chapter=id", "out.mp4")?;
        assert_eq!(found.matches("id=").count(), count, "{route}: {found}");
    }
    Ok(())
}
