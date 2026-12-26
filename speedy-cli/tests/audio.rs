use std::path::Path;
use std::process::Command;

use anyhow::{Result, ensure};

const FPS: usize = 60;
const RATE: usize = 48_000;

fn output(dir: &Path, program: &str, args: &[&str]) -> Result<Vec<u8>> {
    let run = Command::new(program).current_dir(dir).args(args).output()?;
    ensure!(
        run.status.success(),
        "{program} {args:?}: {stderr}",
        stderr = String::from_utf8_lossy(&run.stderr)
    );
    Ok(run.stdout)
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
    args.extend_from_slice(&[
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
    let frames = output(
        dir,
        "ffmpeg",
        &[
            "-v",
            "error",
            "-i",
            name,
            "-an",
            "-vf",
            "scale=2:2,format=gray",
            "-threads:v",
            "1",
            "-f",
            "rawvideo",
            "-",
        ],
    )?;
    Ok(frames
        .as_chunks::<4>()
        .0
        .iter()
        .map(|frame| frame[0] > 140)
        .enumerate()
        .scan(false, |previous, (index, bright)| {
            let onset = bright && !*previous;
            *previous = bright;
            Some(onset.then_some(index as f64 / FPS as f64))
        })
        .flatten()
        .collect())
}

fn samples(dir: &Path, name: &str) -> Result<Vec<i16>> {
    let bytes = output(
        dir,
        "ffmpeg",
        &[
            "-v",
            "error",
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
    let tones: Vec<_> = sound
        .as_chunks::<WINDOW>()
        .0
        .iter()
        .map(|window| window.iter().any(|sample| sample.unsigned_abs() > 1000))
        .enumerate()
        .scan(false, |previous, (index, loud)| {
            let onset = loud && !*previous;
            *previous = loud;
            Some(onset.then_some((index * WINDOW) as f64 / RATE as f64))
        })
        .flatten()
        .collect();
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

#[test]
fn single_clip_retimes_late_audio_with_its_picture() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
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
    output(
        dir,
        env!("CARGO_BIN_EXE_speedy"),
        &[
            "-i",
            "late.mov",
            "-o",
            "out.mp4",
            "--speed",
            "2",
            "--threads",
            "1",
        ],
    )?;
    assert_sync(&flashes(dir, "out.mp4")?, &samples(dir, "out.mp4")?, 1);
    Ok(())
}
