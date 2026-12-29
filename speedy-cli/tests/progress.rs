//! What a terminal shows while the real program and the real FFmpeg run.
#![cfg(unix)]

use std::fs::File;
use std::io::Read;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Command, Stdio};
use std::thread;

use anyhow::{Result, anyhow, ensure};
use rustix::pty::{OpenptFlags, grantpt, openpt, ptsname, unlockpt};

/// With the stand-in of [`assert_honest_bar`], FFmpeg writes no faster than the video plays.
const PACED: &str = "--codec mpeg4 --curves preset=none";

/// Run speedy on `clip.mp4`, 16 s long, with a terminal as its standard error.
/// Returns whether it succeeded and what it wrote there, drawing by drawing.
fn on_terminal(dir: &Path, args: &str, path: &str) -> Result<(bool, Vec<String>)> {
    let source = "-v error -y -f lavfi -i testsrc=s=128x96:r=30:d=16 -f lavfi -i sine=d=16 -c:v mpeg4 clip.mp4";
    let made = Command::new("ffmpeg")
        .current_dir(dir)
        .args(source.split(' '))
        .status()?;
    ensure!(made.success(), "could not generate the clip");

    let terminal = openpt(OpenptFlags::RDWR | OpenptFlags::NOCTTY)?;
    grantpt(&terminal)?;
    unlockpt(&terminal)?;
    let name = ptsname(&terminal, Vec::new())?.into_string()?;
    let screen = File::options().read(true).write(true).open(name)?;
    let mut child = Command::new(env!("CARGO_BIN_EXE_speedy"))
        .current_dir(dir)
        .env("PATH", path)
        .env("TERM", "xterm")
        .env("RUST_LOG_STYLE", "never")
        .env("OMP_NUM_THREADS", "1")
        .args(args.split(' '))
        .stdout(Stdio::null())
        .stderr(screen)
        .spawn()?;
    let reader = thread::spawn(move || {
        let (mut terminal, mut bytes) = (File::from(terminal), Vec::new());
        // Linux reports the end as an error.
        let _ = terminal.read_to_end(&mut bytes);
        bytes
    });
    let status = child.wait()?;
    let bytes = reader.join().map_err(|_| anyhow!("the reader panicked"))?;
    let text = String::from_utf8_lossy(&bytes);
    let drawings = text.split(['\r', '\n']).map(String::from).collect();
    Ok((status.success(), drawings))
}

/// Put a program that runs `script` before the real FFmpeg, and return the `PATH`.
fn stand_in(dir: &Path, script: &str) -> Result<String> {
    let path = std::env::var("PATH")?;
    let bin = dir.join("bin");
    std::fs::create_dir(&bin)?;
    let script = format!("#!/usr/bin/env bash\n{script}\nPATH='{path}'\nexec ffmpeg \"$@\"\n");
    std::fs::write(bin.join("ffmpeg"), script)?;
    std::fs::set_permissions(bin.join("ffmpeg"), PermissionsExt::from_mode(0o755))?;
    Ok(format!("{bin}:{path}", bin = bin.display()))
}

/// The percentages of the bar, each once.
fn percents(drawings: &[String]) -> Vec<u32> {
    let mut percents: Vec<_> = drawings
        .iter()
        .filter(|line| line.contains("] ["))
        .filter_map(|line| line.split_once("% ")?.0.rsplit(' ').next()?.parse().ok())
        .collect();
    percents.dedup();
    percents
}

fn assert_honest_bar(args: &str, steps: &[&str]) -> Result<()> {
    let dir = tempfile::tempdir()?;
    let line = format!("-o out.mp4 {PACED} {args}");
    let paced = r#"set -- "${@/curves=preset=none/curves=preset=none,realtime}""#;
    let path = stand_in(dir.path(), paced)?;
    let (success, drawings) = on_terminal(dir.path(), &line, &path)?;
    ensure!(success, "{args}: {drawings:#?}");
    let percents = percents(&drawings);
    assert!(percents.is_sorted(), "{args}: {percents:?}");
    assert_eq!(percents.last(), Some(&100), "{args}: {percents:?}");
    // The paced part is all of the run, or its first step.
    let paced = if steps.is_empty() { 20..80 } else { 2..24 };
    let seen = percents.iter().filter(|p| paced.contains(*p)).count();
    assert!(seen >= 2, "{args}: {percents:?}");
    // Not even a step is told to be complete before its output is checked.
    let early = drawings.iter().find(|line| line.contains("100.0%"));
    assert_eq!(early, None, "{args}");
    let middle = percents.iter().any(|p| (20..80).contains(p));
    assert!(middle, "{args}: {percents:?}");
    for step in steps {
        let shown = drawings.iter().any(|line| line.contains(step));
        assert!(shown, "{args}: no {step}: {drawings:#?}");
    }
    // Lines of the log do not run into the bar.
    for line in drawings.iter().filter(|line| line.contains(" INFO ")) {
        assert!(!line.contains("[00:"), "{line}");
    }
    Ok(())
}

#[test]
fn the_bar_follows_a_speed_up() -> Result<()> {
    assert_honest_bar("-i clip.mp4 --speed 4", &[])
}

#[test]
fn the_bar_follows_a_stitch() -> Result<()> {
    assert_honest_bar("-i clip.mp4 clip.mp4 --speed 8", &[])
}

#[test]
fn the_bar_goes_once_over_all_steps_of_a_stabilized_run() -> Result<()> {
    let steps = [
        "1/1 grading: ",
        "1/1 analyzing: ",
        "1/1 steadying: ",
        "Adding sound: ",
    ];
    assert_honest_bar("-i clip.mp4 --speed 4 --stabilize", &steps)
}

#[test]
fn the_bar_covers_the_join_of_stabilized_clips() -> Result<()> {
    let steps = ["1/2 steadying: ", "2/2 grading: ", "Joining clips: "];
    assert_honest_bar("-i clip.mp4 clip.mp4 --speed 8 --stabilize", &steps)
}

/// Run with a stand-in that runs `hook` before each FFmpeg that writes a file.
fn hooked(dir: &Path, hook: &str, args: &str) -> Result<(bool, Vec<String>)> {
    let path = stand_in(dir, &format!("[ \"$1\" = -y ] && {{ {hook}; }}"))?;
    on_terminal(dir, args, &path)
}

/// The stand-in says that it wrote more than expected, and then fails.
#[test]
fn a_failed_run_does_not_get_to_100_percent() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let hook = "echo out_time_us=99000000; sleep 1; exit 1";
    let (success, drawings) = hooked(dir.path(), hook, "-i clip.mp4 -o out.mp4")?;
    ensure!(!success, "{drawings:#?}");
    assert_eq!(percents(&drawings), [99], "{drawings:#?}");
    Ok(())
}

/// Sound fails halfway through the 32 s.
#[test]
fn the_bar_does_not_go_back_when_a_stitch_is_made_again() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let hook = "case \"$*\" in *'[a]'*) echo out_time_us=16000000; sleep 1; exit 1;; esac";
    let args = "-i clip.mp4 clip.mp4 -o out.mp4";
    let (success, drawings) = hooked(dir.path(), hook, args)?;
    ensure!(success, "{drawings:#?}");
    let percents = percents(&drawings);
    assert!(percents.contains(&50), "{percents:?}");
    assert!(percents.is_sorted(), "{percents:?}");
    // Once it has shown a percentage, it always does.
    let bars = drawings.iter().skip_while(|line| !line.contains("] ["));
    let without = bars.filter(|line| line.contains("[00:") && !line.contains("] ["));
    assert_eq!(without.count(), 0, "{drawings:#?}");
    Ok(())
}
