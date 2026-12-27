//! What the callback and the error of a run tell, with the real FFmpeg.

use std::path::Path;
use std::process::Command;
use std::sync::mpsc;

use anyhow::{Result, ensure};
use speedy_core::FFmpegCommand;

/// Pictures for some seconds, with a title in Latin-1, as old cameras write it.
fn clip(dir: &Path, name: &str, seconds: u32) -> Result<()> {
    let made = Command::new("ffmpeg")
        .current_dir(dir)
        .args(["-v", "error", "-f", "lavfi", "-i"])
        .arg(format!("testsrc=s=128x96:r=30:d={seconds}"))
        .args(["-c:v", "mpeg4"])
        .args(["-metadata", "title=Caf##", name])
        .status()?;
    ensure!(made.success(), "could not generate {name}");
    let mut bytes = std::fs::read(dir.join(name))?;
    let at = bytes.windows(5).position(|part| part == b"Caf##");
    ensure!(at.is_some(), "no title");
    bytes[at.unwrap_or(0)..][..5].copy_from_slice(b"Caf\xe9s");
    Ok(std::fs::write(dir.join(name), bytes)?)
}

/// Plays the inputs four times as fast, and writes the output no faster than
/// that plays. This encoder puts out its pictures without delay.
fn command(dir: &Path, inputs: &[&str]) -> FFmpegCommand {
    let inputs = inputs.iter().map(|name| dir.join(name)).collect();
    FFmpegCommand::new_multi(inputs, dir.join("out.mp4"))
        .overwrite()
        .speed(4.0, false, Some("30"))
        .video_filter("realtime")
        .video_codec("mpeg4")
}

fn run(command: &FFmpegCommand) -> (Result<()>, Vec<(f64, String)>) {
    let (calls, seen) = mpsc::channel();
    let result = command.execute(move |percent, text| {
        // The receiver is still there: `execute` has not returned.
        let _ = calls.send((percent, text));
    });
    (result, seen.iter().collect())
}

fn assert_honest(calls: &[(f64, String)]) {
    let percents: Vec<_> = calls.iter().map(|(percent, _)| *percent).collect();
    let rising = percents.windows(2).all(|pair| pair[0] < pair[1]);
    assert!(rising, "{percents:?}");
    let middle = percents.iter().filter(|p| (20.0..80.0).contains(*p));
    assert!(middle.count() >= 2, "{percents:?}");
    // No jump to the end.
    let near = percents.iter().any(|p| (70.0..100.0).contains(p));
    assert!(near, "{percents:?}");
    assert_eq!(percents.last(), Some(&100.0), "{percents:?}");
}

#[test]
fn percentages_follow_the_length_of_the_output() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    clip(dir, "in.mp4", 16)?;
    let (result, calls) = run(&command(dir, &["in.mp4"]));
    result?;
    assert_honest(&calls);
    Ok(())
}

#[test]
fn a_stitch_counts_all_its_clips() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    clip(dir, "in.mp4", 8)?;
    let command = command(dir, &["in.mp4", "in.mp4"]).concat_normalize(128, 96, "30");
    let (result, calls) = run(&command);
    result?;
    assert_honest(&calls);
    Ok(())
}

/// Without `concat_normalize` only the first input is played.
#[test]
fn inputs_that_are_not_played_do_not_count() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    clip(dir, "in.mp4", 16)?;
    let (result, calls) = run(&command(dir, &["in.mp4", "in.mp4", "in.mp4"]));
    result?;
    assert_honest(&calls);
    Ok(())
}

#[test]
fn without_a_length_there_is_a_sign_of_life() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    clip(dir, "in.mp4", 8)?;
    let live = Command::new("ffmpeg")
        .current_dir(dir)
        .args("-v error -i in.mp4 -c copy -live 1 in.mkv".split(' '))
        .status()?;
    ensure!(live.success(), "could not generate in.mkv");
    let (result, mut calls) = run(&command(dir, &["in.mkv"]));
    result?;
    assert_eq!(calls.pop().map(|(percent, _)| percent), Some(100.0));
    assert!(calls.len() >= 2, "{calls:?}");
    for (percent, text) in calls {
        assert!(percent == 0.0 && text.ends_with(" s done"), "{text}");
    }
    Ok(())
}

#[test]
fn a_failed_run_tells_the_reason_and_never_100_percent() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    clip(dir, "in.mp4", 16)?;
    let (result, calls) = run(&command(dir, &["in.mp4"]).video_codec("no_such_encoder"));
    let error = format!("{error:#}", error = result.expect_err("it succeeded"));
    assert!(error.contains("no_such_encoder"), "{error}");
    // What the file says about its owner stays out of it.
    assert!(!error.contains("Caf"), "{error}");
    assert!(calls.is_empty(), "{calls:?}");
    Ok(())
}

/// More metadata than is kept of the messages, so that these begin anew in the
/// middle of it.
#[test]
fn long_metadata_stays_out_of_the_error() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    clip(dir, "in.mp4", 1)?;
    let title = "+48.2000+016.3000/".repeat(10) + "\\\n";
    let title = format!(
        ";FFMETADATA1\ntitle={title}end\n",
        title = title.repeat(1000)
    );
    std::fs::write(dir.join("title.txt"), title)?;
    let made = Command::new("ffmpeg")
        .current_dir(dir)
        .args("-v error -i in.mp4 -i title.txt -map_metadata 1 -c copy long.mp4".split(' '))
        .status()?;
    ensure!(made.success(), "could not generate long.mp4");
    let (result, _) = run(&command(dir, &["long.mp4"]).video_codec("no_such_encoder"));
    let error = format!("{error:#}", error = result.expect_err("it succeeded"));
    assert!(error.contains("no_such_encoder"), "{error}");
    assert!(!error.contains("+016"), "{error}");
    Ok(())
}
