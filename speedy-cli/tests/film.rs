//! Which of the pictures in a file is the film, and what is known about it.

use std::path::Path;
use std::process::Command;

use anyhow::{Context, Result, ensure};
use speedy_core::{get_video_info, stabilize};

fn output(dir: &Path, program: &str, line: &str) -> Result<Vec<u8>> {
    let run = Command::new(program)
        .current_dir(dir)
        // On a busy machine the threads of vid.stab mostly wait for each other.
        .env("OMP_NUM_THREADS", "1")
        .args(line.split(' '))
        .output()?;
    let log = String::from_utf8_lossy(&run.stderr);
    ensure!(run.status.success(), "{program} {line}: {log}");
    Ok(run.stdout)
}

fn speedy(dir: &Path, route: &str) -> Result<()> {
    let line = format!("{route} -o out.mp4 --threads 1");
    output(dir, env!("CARGO_BIN_EXE_speedy"), &line)?;
    Ok(())
}

/// `film.mp4`, a red film without colour tags, `tagged.mp4`, the same with
/// metadata named like details of a film, and `covered.mp4`, which has a blue
/// cover picture with colour tags.
fn clips(dir: &Path) -> Result<()> {
    for line in [
        "-f lavfi -i color=red:s=128x96:r=30:d=1 -f lavfi -i sine=d=1.5 -c:v libx264 -pix_fmt yuv420p film.mp4",
        "-f lavfi -i color=blue:s=64x48 -frames:v 1 -pix_fmt yuvj420p cover.jpg",
        "-i film.mp4 -c copy -movflags use_metadata_tags -metadata color_space=bt2020nc -metadata color_range=pc tagged.mp4",
        "-i film.mp4 -i cover.jpg -map 0 -map 1 -c copy -disposition:v:1 attached_pic covered.mp4",
    ] {
        output(dir, "ffmpeg", &format!("-v error {line}"))?;
    }
    Ok(())
}

/// Copy an MP4 with the metadata, and so the cover, before the tracks. The size
/// of all that stays the same, so the offsets in it still fit.
fn cover_first(dir: &Path, from: &str, to: &str) -> Result<()> {
    fn atoms(mut bytes: &[u8]) -> Result<Vec<&[u8]>> {
        let mut atoms = Vec::new();
        while let Some(size) = bytes.first_chunk() {
            let (atom, rest) = bytes
                .split_at_checked(u32::from_be_bytes(*size) as usize)
                .context("cut short")?;
            atoms.push(atom);
            bytes = rest;
        }
        Ok(atoms)
    }
    let file = std::fs::read(dir.join(from))?;
    let mut copy = Vec::new();
    for atom in atoms(&file)? {
        if &atom[4..8] != b"moov" {
            copy.extend_from_slice(atom);
            continue;
        }
        let mut parts = atoms(&atom[8..])?;
        parts.sort_by_key(|part| &part[4..8] == b"trak");
        copy.extend_from_slice(&atom[..8]);
        copy.extend(parts.concat());
    }
    std::fs::write(dir.join(to), copy)?;
    let line = format!("-v error -show_entries stream=codec_name -of csv=p=0 {to}");
    let first = output(dir, "ffprobe", &line)?;
    ensure!(first.starts_with(b"mjpeg"), "the cover is not first");
    Ok(())
}

#[test]
fn a_film_is_described_by_its_own_data() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    clips(dir)?;
    cover_first(dir, "covered.mp4", "first.mp4")?;
    for name in ["tagged.mp4", "covered.mp4", "first.mp4"] {
        let info = get_video_info(dir.join(name))?;
        assert_eq!((info.width, info.height), (128, 96), "{name}");
        let tags = (&info.color_space, &info.color_range);
        assert_eq!(tags, (&None, &None), "{name}");
        assert_eq!((info.fps, info.video_duration), (30.0, Some(1.0)), "{name}");
        // That of the longest track.
        assert!((info.duration - 1.5).abs() < 0.1, "{name}: {info:?}");
        assert_eq!(stabilize::frame_count(&dir.join(name)), Some(30), "{name}");
    }
    // With nothing else to show, the cover it is.
    let song = "-v error -i film.mp4 -i cover.jpg -map 0:a -map 1 -c copy -disposition:v attached_pic song.mp4";
    output(dir, "ffmpeg", song)?;
    assert_eq!(get_video_info(dir.join("song.mp4"))?.width, 64);
    Ok(())
}

#[test]
fn a_cover_before_the_film_does_not_become_the_output() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    clips(dir)?;
    cover_first(dir, "covered.mp4", "first.mp4")?;
    for (route, frames) in [
        ("first.mp4", 30),
        ("first.mp4 --contrast 1.1", 30),
        ("first.mp4 --speed 2", 15),
        ("first.mp4 film.mp4", 60),
        ("first.mp4 --stabilize", 30),
        ("film.mp4 first.mp4 --stabilize", 60),
    ] {
        speedy(dir, &format!("-i {route}"))?;
        let info = get_video_info(dir.join("out.mp4"))?;
        assert_eq!((info.width, info.height), (128, 96), "{route}");
        assert!(info.has_audio, "{route}");
        let line = "-v error -i out.mp4 -vf scale=1:1 -pix_fmt rgb24 -f rawvideo -";
        let pixels = output(dir, "ffmpeg", line)?;
        let (pixels, _) = pixels.as_chunks::<3>();
        assert_eq!(pixels.len(), frames, "{route}");
        let red = pixels.iter().all(|[r, _, b]| *r > 200 && *b < 50);
        assert!(red, "{route}: {pixels:?}");
    }
    Ok(())
}

/// The two passes on their own, as the library offers them.
#[test]
fn the_passes_of_a_stabilization_take_the_film_too() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    clips(dir)?;
    cover_first(dir, "covered.mp4", "first.mp4")?;
    let [input, output, trf] = ["first.mp4", "out.mkv", "t.trf"].map(|name| dir.join(name));
    let params = stabilize::VidstabParams::default();
    let options = stabilize::EncodeOpts {
        codec: "libx264",
        rate: None,
        threads: None,
    };
    stabilize::detect(&input, &trf, &params, 1)?;
    stabilize::transform(&input, &output, &trf, &options, &params, 1)?;
    assert_eq!(stabilize::frame_count(&output), Some(30));
    assert_eq!(get_video_info(&output)?.width, 128);
    Ok(())
}

/// Before 9.1 ffprobe prints a rate of MPEG-TS twice if asked for that alone.
#[test]
fn a_transport_stream_keeps_its_exact_rate() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    let clip = "-v error -f lavfi -i testsrc=s=128x96:r=30000/1001:d=1 -c:v libx264 in.ts";
    output(dir, "ffmpeg", clip)?;
    for route in ["-i in.ts --speed 2", "-i in.ts in.ts"] {
        speedy(dir, route)?;
        let line = "-v error -show_entries stream=r_frame_rate -of csv=p=0 out.mp4";
        let rate = String::from_utf8(output(dir, "ffprobe", line)?)?;
        assert_eq!(rate.trim(), "30000/1001", "{route}");
    }
    Ok(())
}
