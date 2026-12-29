//! Runs the real binary against real FFmpeg on small generated clips: these
//! cases are about what FFmpeg accepts and which files end up overwritten.

use std::path::Path;
use std::process::{Command, Output};

use anyhow::{Context, Result, ensure};
use tempfile::TempDir;

/// A temp dir with `a.mp4` and `b.mp4` (short clips with sound).
fn clips() -> Result<TempDir> {
    let dir = tempfile::tempdir()?;
    for name in ["a.mp4", "b.mp4"] {
        let made = Command::new("ffmpeg")
            .current_dir(&dir)
            .args(["-v", "error", "-f", "lavfi", "-i", "testsrc=d=0.4:s=128x96"])
            .args(["-f", "lavfi", "-i", "sine=d=0.4", "-pix_fmt", "yuv420p"])
            .arg(name)
            .status()?;
        ensure!(made.success(), "could not generate {name}");
    }
    Ok(dir)
}

fn speedy(dir: &Path, args: &[&str]) -> Result<Output> {
    Ok(Command::new(env!("CARGO_BIN_EXE_speedy"))
        .current_dir(dir)
        .args(args)
        .output()?)
}

fn stderr(output: &Output) -> String {
    String::from_utf8_lossy(&output.stderr).into_owned()
}

#[test]
fn an_output_that_is_also_an_input_is_refused_and_left_alone() -> Result<()> {
    let dir = clips()?;
    let dir = dir.path();
    std::fs::create_dir(dir.join("sub"))?;
    std::fs::hard_link(dir.join("a.mp4"), dir.join("sub/hard.mp4"))?;
    let mut outputs = vec!["a.mp4", "sub/../a.mp4", "sub/hard.mp4"];
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink("../a.mp4", dir.join("sub/soft.mp4"))?;
        outputs.push("sub/soft.mp4");
    }

    let before = std::fs::read(dir.join("a.mp4"))?;
    for output in outputs {
        for args in [
            &["-i", "a.mp4", "-o", output, "--stabilize"][..],
            &["-i", "a.mp4", "-o", output],
            &["-i", "b.mp4", "a.mp4", "-o", output, "--stabilize"],
            // A directory that holds the output: either a source clip or the
            // result of an earlier run, which must not be stitched back in.
            &["-i", ".", "-o", output],
        ] {
            let run = speedy(dir, args)?;
            let log = stderr(&run);
            assert!(
                std::fs::read(dir.join("a.mp4"))? == before,
                "{args:?} changed the source clip"
            );
            assert!(!run.status.success(), "{args:?} was accepted");
            assert!(log.contains("is also an input"), "{args:?}: {log}");
        }
    }

    // An existing output that is not an input is still overwritten.
    std::fs::write(dir.join("out.mp4"), "old")?;
    let run = speedy(dir, &["-i", "a.mp4", "-o", "out.mp4"])?;
    assert!(run.status.success(), "{log}", log = stderr(&run));
    assert!(std::fs::metadata(dir.join("out.mp4"))?.len() > 3);
    Ok(())
}

#[test]
fn documented_selective_color_and_portrait_preset_run() -> Result<()> {
    let dir = clips()?;
    for args in [
        ["--selective-color", "reds=0.1:0:-0.1:0,blues=-0.1:0:0.1:0"],
        ["--preset", "portrait"],
    ] {
        let run = speedy(
            dir.path(),
            &["-i", "a.mp4", "-o", "out.mp4", args[0], args[1]],
        )?;
        assert!(run.status.success(), "{args:?}: {log}", log = stderr(&run));
    }
    Ok(())
}

#[test]
fn log_profile_without_a_lut_warns() -> Result<()> {
    let dir = clips()?;
    for profile in ["s-log", "c-log", "v-log", "f-log"] {
        let run = speedy(
            dir.path(),
            &["-i", "a.mp4", "-o", "out.mp4", "--profile", profile],
        )?;
        let log = stderr(&run);
        assert!(run.status.success(), "{profile}: {log}");
        assert!(
            log.contains("skipping color conversion"),
            "{profile}: {log}"
        );
    }
    Ok(())
}

#[cfg(unix)]
#[test]
fn names_with_ffmpeg_syntax_are_taken_literally() -> Result<()> {
    let dir = clips()?;
    let dir = dir.path();
    std::fs::rename(dir.join("a.mp4"), dir.join("12:30.mp4"))?;
    // FFmpeg says this about an output that is not complete.
    let message = "Error writing trailer of b.mp4";
    std::fs::copy(dir.join("b.mp4"), dir.join(message))?;
    let cube = format!("LUT_3D_SIZE 2\n{}", "0 0 0\n".repeat(8));
    for (input, lut) in [
        ("12:30.mp4", "plain.cube"),
        (message, "plain.cube"),
        ("b.mp4", "x:y.cube"),
        ("b.mp4", "it's.cube"),
        ("b.mp4", r"a\b.cube"),
        ("b.mp4", " spaced.cube"),
    ] {
        std::fs::write(dir.join(lut), &cube)?;
        // The speed change makes speedy probe the frame rate as well.
        let args = ["-i", input, "-o", "out.mp4", "--lut", lut, "--speed", "2"];
        let run = speedy(dir, &args)?;
        assert!(run.status.success(), "{args:?}: {log}", log = stderr(&run));
    }
    Ok(())
}

/// The largest difference between neighbouring frames, away from the borders: one
/// frame out of place is enough to make a video jump. The second number is the
/// detail in the last frame, the difference between neighbouring pixels.
fn jitter_and_detail(video: &Path) -> Result<(u64, u64)> {
    const FRAME: usize = 160 * 120;
    let run = Command::new("ffmpeg")
        .args(["-v", "error", "-i"])
        .arg(video)
        .args(["-vf", "crop=160:120", "-f", "rawvideo", "-pix_fmt", "gray"])
        .arg("-")
        .output()?;
    let (frames, _) = run.stdout.as_chunks::<FRAME>();
    ensure!(frames.len() > 20, "{log}", log = stderr(&run));
    let difference = |a: &[u8], b: &[u8]| -> u64 {
        let pixels = a.iter().zip(b);
        pixels.map(|(a, b)| u64::from(a.abs_diff(*b))).sum()
    };
    let jumps = frames.windows(2).map(|pair| difference(&pair[0], &pair[1]));
    let last = frames.last().context("no frames")?;
    Ok((
        jumps.max().context("one frame")?,
        difference(last, &last[1..]),
    ))
}

#[test]
fn stabilizing_steadies_a_shaky_clip() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let dir = dir.path();
    let shake = "crop=240:180:x='40+12*sin(n*1.7)':y='30+9*cos(n*2.3)'";
    let made = Command::new("ffmpeg")
        .current_dir(dir)
        .args(["-v", "error", "-f", "lavfi", "-i"])
        .arg("color=gray:s=20x15:r=25,noise=alls=100,scale=320x240:flags=bicubic")
        .args(["-t", "1", "-vf", shake, "-pix_fmt", "yuv420p", "shaky.mp4"])
        .status()?;
    ensure!(made.success(), "could not generate the clip");
    let run = speedy(dir, &["-i", "shaky.mp4", "-o", "out.mp4", "--stabilize"])?;
    assert!(run.status.success(), "{log}", log = stderr(&run));
    let (before, picture) = jitter_and_detail(&dir.join("shaky.mp4"))?;
    let (after, steadied) = jitter_and_detail(&dir.join("out.mp4"))?;
    assert!(after < before / 20, "{before} before, {after} after");
    // A blank video would be steady too.
    assert!(steadied > picture / 2, "detail: {picture}, now {steadied}");
    Ok(())
}

/// `exec` keeps the shell's pid, so the shell can plant the directory name a
/// pid-based scheme would use, with a link to someone else's file inside.
#[cfg(unix)]
#[test]
fn stabilization_ignores_a_planted_temp_dir() -> Result<()> {
    let dir = clips()?;
    let tmp = dir.path().join("tmp");
    std::fs::create_dir(&tmp)?;
    std::fs::write(dir.path().join("victim"), "precious")?;
    let run = Command::new("sh")
        .current_dir(dir.path())
        .env("TMPDIR", &tmp)
        .args([
            "-c",
            r#"d="$TMPDIR/speedy-stab-$$-0"; mkdir "$d" && ln -s ../../victim "$d/graded_0.mkv" && exec "$0" "$@""#,
            env!("CARGO_BIN_EXE_speedy"),
        ])
        .args(["-i", "a.mp4", "-o", "out.mp4", "--stabilize"])
        .output()?;
    assert!(run.status.success(), "{log}", log = stderr(&run));
    assert_eq!(std::fs::read(dir.path().join("victim"))?, b"precious");
    // Only the planted directory is left: speedy removed its own.
    assert_eq!(std::fs::read_dir(&tmp)?.count(), 1);
    Ok(())
}

/// Runs speedy with scripts named `ffmpeg` and `ffprobe` first on `PATH`: they
/// run the shell code `hook`, then the real program. The code sees the last
/// argument, usually the output path, as `$last`.
#[cfg(unix)]
fn hooked(dir: &Path, hook: &str) -> Result<Command> {
    use std::os::unix::fs::PermissionsExt;
    let path = std::env::var("PATH")?;
    let bin = dir.join("bin");
    std::fs::create_dir_all(&bin)?;
    for name in ["ffmpeg", "ffprobe"] {
        let script =
            format!("#!/bin/sh\nfor last; do :; done\n{hook}\nPATH='{path}'\nexec {name} \"$@\"\n");
        std::fs::write(bin.join(name), script)?;
        std::fs::set_permissions(bin.join(name), PermissionsExt::from_mode(0o755))?;
    }
    let mut command = Command::new(env!("CARGO_BIN_EXE_speedy"));
    command
        .current_dir(dir)
        .env("PATH", format!("{bin}:{path}", bin = bin.display()));
    Ok(command)
}

#[cfg(unix)]
#[test]
fn missing_vid_stab_is_found_before_any_encode() -> Result<()> {
    let dir = clips()?;
    let encodes = dir.path().join("encodes");
    let hook = format!(
        "case \"$*\" in *-filters*) echo ' .. scale V->V'; exit;; -y*) echo >>'{encodes}';; esac",
        encodes = encodes.display()
    );
    let run = hooked(dir.path(), &hook)?
        .args(["-i", "a.mp4", "-o", "out.mp4", "--stabilize"])
        .output()?;
    let log = stderr(&run);
    assert!(!run.status.success(), "{log}");
    assert!(log.contains("vid.stab"), "{log}");
    assert!(!encodes.exists(), "{log}");
    Ok(())
}

#[cfg(unix)]
#[test]
fn an_unusable_output_format_is_found_before_any_encode() -> Result<()> {
    let dir = clips()?;
    let encodes = dir.path().join("encodes");
    let hook = format!("case \"$*\" in -y*) echo >>'{}';; esac", encodes.display());
    // No format, an unknown one, and one that does not take H.264.
    for (output, message) in [
        ("out", "Output out needs an extension"),
        ("out.foo", "Cannot write out.foo with libx264"),
        ("out.webm", "Cannot write out.webm with libx264"),
    ] {
        let run = hooked(dir.path(), &hook)?
            .args(["-i", "a.mp4", "-o", output, "--stabilize"])
            .output()?;
        let log = stderr(&run);
        assert!(!run.status.success(), "{log}");
        assert!(log.contains(message), "{log}");
        assert!(!encodes.exists(), "{log}");
    }
    // H.265 does not take the size of the first clip, nor H.264 that of the other,
    // but they take that of the output.
    for (size, args) in [
        ("8:8", "--codec h265 --scale 160:96"),
        ("161:90,format=yuv444p", "--scale 158:-1"),
    ] {
        let made = Command::new("ffmpeg")
            .current_dir(&dir)
            .args(["-v", "error", "-y", "-i", "a.mp4", "-vf"])
            .args([&format!("scale={size}"), "odd.mp4"])
            .status()?;
        ensure!(made.success());
        let args = format!("-i odd.mp4 -o scaled.mp4 --stabilize {args}");
        let run = speedy(dir.path(), &args.split(' ').collect::<Vec<_>>())?;
        assert!(run.status.success(), "{args}: {}", stderr(&run));
    }
    Ok(())
}

/// First only the stitch fails, also with more sound than FFmpeg holds back for
/// a picture that ends early. Then all that has a picture fails, then the sound
/// and also the stitch without it, and then all that writes more than 40 kB,
/// which is enough for the picture.
#[cfg(unix)]
#[test]
fn a_stitch_that_fails_for_another_reason_than_its_sound_is_not_made_silent() -> Result<()> {
    let dir = clips()?;
    let dir = dir.path();
    let fail = |of: &str| format!("case \"$*\" in *{of}*) echo 'no such luck' >&2; exit 1;; esac");
    let made = Command::new("ffmpeg")
        .current_dir(dir)
        .args(["-v", "error", "-stream_loop", "19", "-i", "a.mp4"])
        .args(["-c", "copy", "long.mp4"])
        .status()?;
    ensure!(made.success(), "could not generate long.mp4");
    let limit = "trap '' XFSZ; ulimit -f 80".to_string();
    let first = "Error: FFmpeg failed";
    let both = "Error: Stitching failed with sound (";
    for (hook, clip, out, message, stitches) in [
        (fail("'[v0]'"), "a.mp4", "out.mp4", first, 1),
        (fail("'[v0]'"), "long.mp4", "out.flv", first, 1),
        (fail("'[v]'"), "a.mp4", "out.mp4", first, 1),
        (fail("'[v0]'*|*'[a]'"), "a.mp4", "out.mp4", both, 2),
        (limit, "a.mp4", "out.mxf", "too large", 1),
    ] {
        std::fs::write(dir.join(out), "older")?;
        let run = hooked(dir, &hook)?
            .args(["-i", clip, clip, "-o", out])
            .output()?;
        let log = stderr(&run);
        assert!(!run.status.success(), "{log}");
        assert!(log.contains(message), "{log}");
        assert_eq!(log.matches("Executing FFmpeg").count(), stitches, "{log}");
        assert_eq!(std::fs::read(dir.join(out))?, b"older");
    }
    Ok(())
}

#[cfg(unix)]
#[test]
fn a_built_in_lut_that_cannot_be_written_stops_the_run() -> Result<()> {
    let dir = clips()?;
    let run = Command::new(env!("CARGO_BIN_EXE_speedy"))
        .current_dir(&dir)
        .env("TMPDIR", dir.path().join("missing"))
        .args(["-i", "a.mp4", "-o", "out.mp4", "--profile", "d-log"])
        .args(["--output-color", "rec709"])
        .output()?;
    let log = stderr(&run);
    assert!(!run.status.success(), "{log}");
    assert!(log.contains("built-in LUT"), "{log}");
    assert!(!dir.path().join("out.mp4").exists(), "{log}");
    Ok(())
}

/// Encoders crash now and then; an error that FFmpeg reports comes again.
#[cfg(unix)]
#[test]
fn a_stabilization_pass_is_repeated_only_after_a_crash() -> Result<()> {
    let dir = clips()?;
    let log = dir.path().join("attempts");
    let crash_once = format!(
        "[ $(wc -l <'{log}') = 1 ] && kill -SEGV $$",
        log = log.display()
    );
    for filter in ["vidstabdetect", "vidstabtransform"] {
        for (end, attempts) in [("exit 1", 1), (&crash_once, 2)] {
            std::fs::write(&log, "")?;
            let hook = format!(
                "case \"$*\" in *{filter}*) echo >>'{log}'; {end};; esac",
                log = log.display()
            );
            let run = hooked(dir.path(), &hook)?
                .args(["-i", "a.mp4", "-o", "out.mp4", "--stabilize"])
                .output()?;
            let case = format!("{filter}, {end}: {log}", log = stderr(&run));
            assert_eq!(std::fs::read(&log)?.len(), attempts, "{case}");
            assert_eq!(run.status.success(), attempts == 2, "{case}");
        }
    }
    Ok(())
}

fn names(dir: &Path) -> Result<Vec<String>> {
    let mut names = std::fs::read_dir(dir)?
        .map(|entry| Ok(entry?.file_name().to_string_lossy().into_owned()))
        .collect::<Result<Vec<_>>>()?;
    names.sort();
    Ok(names)
}

#[cfg(unix)]
#[test]
fn ffmpeg_never_reads_our_standard_input() -> Result<()> {
    use std::io::Seek;
    let dir = clips()?;
    let dir = dir.path();
    std::fs::write(dir.join("list"), "b.mov\nq.mov\n")?;
    for args in [
        &["-i", "a.mp4", "-o", "out.mp4", "--speed", "2"][..],
        &["-i", "a.mp4", "b.mp4", "-o", "out.mp4", "--stabilize"],
    ] {
        // The child shares the file offset, so it shows what anyone read.
        let mut list = std::fs::File::open(dir.join("list"))?;
        let run = hooked(dir, "cat >/dev/null")?
            .args(args)
            .stdin(list.try_clone()?)
            .output()?;
        assert!(run.status.success(), "{args:?}: {log}", log = stderr(&run));
        assert_eq!(list.stream_position()?, 0, "{args:?} read the list");
    }
    Ok(())
}

#[cfg(unix)]
#[test]
fn no_pass_gets_both_rate_controls() -> Result<()> {
    let dir = clips()?;
    let dir = dir.path();
    for args in [
        &["-i", "a.mp4", "-o", "out.mp4"][..],
        &["-i", "a.mp4", "-o", "out.mp4", "--stabilize"],
        &["-i", "a.mp4", "b.mp4", "-o", "out.mp4", "--stabilize"],
    ] {
        let _ = std::fs::remove_file(dir.join("log"));
        let log = format!("echo \"$*\" >>'{dir}/log'", dir = dir.display());
        let run = hooked(dir, &log)?
            .args(args)
            .args(["--bitrate", "1"])
            .output()?;
        assert!(run.status.success(), "{args:?}: {log}", log = stderr(&run));
        let log = std::fs::read_to_string(dir.join("log"))?;
        assert!(log.contains("-b:v 1M"), "{args:?}: {log}");
        for pass in log.lines() {
            assert!(!(pass.contains("-crf") && pass.contains("-b:v")), "{pass}");
        }
    }
    Ok(())
}

/// Over a damaged file FFmpeg can print gigabytes.
#[cfg(unix)]
#[test]
fn a_failed_run_shows_the_last_messages_and_keeps_few() -> Result<()> {
    let dir = clips()?;
    let hook = r#"case "$1" in -y) awk 'BEGIN { for (i = 1; i <= 200000; i++) print "message", i }' >&2; exit 1;; esac"#;
    let run = |level: &str| -> Result<String> {
        let run = hooked(dir.path(), hook)?
            .env("RUST_LOG", level)
            // A backtrace after the error would count, too.
            .env("RUST_BACKTRACE", "0")
            .args(["-i", "a.mp4", "-o", "out.mp4"])
            .output()?;
        assert!(!run.status.success());
        Ok(stderr(&run))
    };
    let log = run("off")?;
    assert!(log.contains("message 199999\n"), "{log}");
    assert!(log.len() < 4096, "{length} bytes", length = log.len());
    // The rest of what is kept.
    let log = run("debug")?;
    assert!(log.contains("message 1\n"), "{log}");
    assert!(log.contains(" bytes left out]"), "{log}");
    // 64 KiB, which the logger indents.
    assert!(log.len() < 100_000, "{length} bytes", length = log.len());
    Ok(())
}

/// FFmpeg opens the output, or `file` next to it, writes a part of it, and then
/// fails, or hangs until speedy gets a signal.
#[cfg(unix)]
fn assert_unfinished_run_changes_nothing(
    route: &[&str],
    file: &str,
    ends: &[(&str, Option<&str>)],
) -> Result<()> {
    let clips = clips()?;
    let dir = clips.path();
    let out = dir.join("out");
    std::fs::create_dir(&out)?;
    for &(end, signal) in ends {
        for old in [None, Some("precious")] {
            let started = dir.join("started");
            let _ = std::fs::remove_file(&started);
            let _ = std::fs::remove_file(out.join("out.mp4"));
            if let Some(old) = old {
                std::fs::write(out.join("out.mp4"), old)?;
            }
            let hook = format!(
                "case \"$1 $last\" in -y*'{out}'/*/{file}) echo partial >\"$last\"; echo >'{started}'; {end};; esac",
                out = out.display(),
                started = started.display()
            );
            let mut child = hooked(dir, &hook)?
                .arg("-i")
                .args(route)
                .args(["-o", "out/out.mp4"])
                .env("AV_LOG_FORCE_COLOR", "1")
                .spawn()?;
            if let Some(signal) = signal {
                while !started.exists() && child.try_wait()?.is_none() {
                    std::thread::sleep(std::time::Duration::from_millis(10));
                }
                let kill = format!("kill -{signal} {pid}", pid = child.id());
                Command::new("sh").args(["-c", &kill]).status()?;
            }
            let status = child.wait()?;
            let case = format!("{end}, {signal:?}, {old:?}, {route:?}: {status}");
            assert!(!status.success(), "{case}");
            // Dying of the signal is what stops a shell loop around speedy.
            use std::os::unix::process::ExitStatusExt;
            assert_eq!(status.signal().is_some(), signal.is_some(), "{case}");
            let kept = std::fs::read_to_string(out.join("out.mp4")).ok();
            assert_eq!(kept.as_deref(), old, "{case}");
            assert_eq!(names(&out)?.len(), old.iter().count(), "{case}");
        }
    }
    Ok(())
}

/// Something changes during the encode, so that the last step fails.
#[cfg(unix)]
#[test]
fn a_finished_video_that_cannot_be_moved_is_kept() -> Result<()> {
    for (change, folder) in [("mv out moved", "moved"), ("chmod 444 out/out.mp4", "out")] {
        let clips = clips()?;
        let dir = clips.path();
        std::fs::create_dir(dir.join("out"))?;
        std::fs::write(dir.join("out/out.mp4"), "old")?;
        let path = std::env::var("PATH")?;
        let hook = format!(
            "case \"$1 $last\" in '-y '*/out.mp4) PATH='{path}' ffmpeg \"$@\" || exit; cd '{dir}'; {change}; exit;; esac",
            dir = dir.display()
        );
        let run = hooked(dir, &hook)?
            .args(["-i", "a.mp4", "-o", "out/out.mp4"])
            .output()?;
        let log = stderr(&run);
        assert!(!run.status.success(), "{change}: {log}");
        assert!(log.contains("The video is finished"), "{change}: {log}");
        let folder = dir.join(folder);
        assert_eq!(std::fs::read(folder.join("out.mp4"))?, b"old", "{change}");
        let [staging, _] = &names(&folder)?[..] else {
            anyhow::bail!("{change}: not kept: {log}");
        };
        assert!(log.contains(staging.as_str()), "{change}: {log}");
        let kept = speedy_core::get_video_info(folder.join(staging).join("out.mp4"))?;
        assert_eq!(kept.width, 128, "{change}");
    }
    Ok(())
}

/// Somebody moves a file to the output path during the encode. It is not replaced,
/// least of all if it is an input, of which that is now the only copy.
#[cfg(unix)]
#[test]
fn a_file_that_gets_in_the_way_during_a_run_is_not_replaced() -> Result<()> {
    for (old, change) in [
        (Some("old"), "mv a.mp4 out.mp4"),
        // As a move from another drive does it.
        (Some("old"), "cp -p a.mp4 out.mp4; rm a.mp4"),
        (None, "mv a.mp4 out.mp4"),
    ] {
        let clips = clips()?;
        let dir = clips.path();
        let source = std::fs::read(dir.join("a.mp4"))?;
        if let Some(old) = old {
            std::fs::write(dir.join("out.mp4"), old)?;
        }
        let path = std::env::var("PATH")?;
        let hook = format!(
            "case \"$1 $last\" in '-y '*/out.mp4) PATH='{path}' ffmpeg \"$@\" || exit; PATH='{path}'; {change}; exit;; esac"
        );
        let run = hooked(dir, &hook)?
            .args(["-i", "a.mp4", "-o", "out.mp4"])
            .output()?;
        let log = stderr(&run);
        assert!(!run.status.success(), "{change}: {log}");
        assert!(log.contains("is not the file"), "{change}: {log}");
        assert_eq!(std::fs::read(dir.join("out.mp4"))?, source, "{change}");
        let kept = names(dir)?;
        let kept = kept.iter().find(|name| name.starts_with(".speedy-tmp-"));
        let kept = dir.join(kept.context("not kept")?).join("out.mp4");
        assert_eq!(speedy_core::get_video_info(kept)?.width, 128);
    }
    Ok(())
}

/// Else a folder of long clips needs several times its size.
#[cfg(unix)]
#[test]
fn intermediate_files_go_as_soon_as_their_clip_is_stable() -> Result<()> {
    let dir = clips()?;
    let dir = dir.path();
    let tmp = dir.join("tmp");
    std::fs::create_dir(&tmp)?;
    let hook = r#"case "$last" in
        */graded_1.mkv) [ -e seen ] || (cd "${last%/*}" && echo *) >seen;;
    esac"#;
    let run = hooked(dir, hook)?
        .env("TMPDIR", &tmp)
        .args(["-i", "a.mp4", "b.mp4", "-o", "out.mp4", "--stabilize"])
        .output()?;
    assert!(run.status.success(), "{log}", log = stderr(&run));
    let seen = std::fs::read_to_string(dir.join("seen"))?;
    assert_eq!(seen.trim(), "metadata.txt stab_0.mkv");
    Ok(())
}

/// A new file gets our main group, whose members the old one may shut out.
#[cfg(unix)]
#[test]
fn a_replaced_output_keeps_its_group() -> Result<()> {
    use std::os::unix::fs::{MetadataExt, chown};
    let dir = clips()?;
    let out = dir.path().join("out.mp4");
    std::fs::write(&out, "old")?;
    let main = out.metadata()?.gid();
    let groups = Command::new("id").arg("-G").output()?.stdout;
    let Some(other) = String::from_utf8(groups)?
        .split_whitespace()
        .filter_map(|id| id.parse().ok())
        .find(|&id| id != main && chown(&out, None, Some(id)).is_ok())
    else {
        eprintln!("skipped: we are in one group only");
        return Ok(());
    };
    let run = speedy(dir.path(), &["-i", "a.mp4", "-o", "out.mp4"])?;
    assert!(run.status.success(), "{log}", log = stderr(&run));
    assert_eq!(out.metadata()?.gid(), other);
    Ok(())
}

#[cfg(unix)]
const ENDS: [(&str, Option<&str>); 4] = [
    ("exit 1", None),
    // Both pipes stay full.
    ("exec yes >&2", Some("INT")),
    ("exec yes", Some("TERM")),
    // FFmpeg 5.1 on a full disk, with much to say before and after.
    (
        "yes | head -n 50000 >&2; echo \"${AV_LOG_FORCE_COLOR}Error writing trailer of x: No space left\" >&2; yes | head -n 50000 >&2; exit 0",
        None,
    ),
];

#[cfg(unix)]
#[test]
fn a_failed_or_interrupted_run_leaves_the_output_alone() -> Result<()> {
    assert_unfinished_run_changes_nothing(&["a.mp4"], "out.mp4", &ENDS)
}

#[cfg(unix)]
#[test]
fn a_failed_or_interrupted_stabilized_run_leaves_the_output_alone() -> Result<()> {
    assert_unfinished_run_changes_nothing(&["a.mp4", "--stabilize"], "out.mp4", &ENDS)
}

/// Here a failure keeps the picture.
#[cfg(unix)]
#[test]
fn an_interrupt_while_sound_is_added_leaves_the_output_alone() -> Result<()> {
    assert_unfinished_run_changes_nothing(&["a.mp4", "--stabilize"], "sound.mp4", &ENDS[1..2])
}

/// Not the sound is at fault here, so there is no silent video in the place of
/// the old one. The picture took long to make, and is kept.
#[cfg(unix)]
#[test]
fn a_stabilized_picture_is_kept_apart_if_its_sound_cannot_be_added() -> Result<()> {
    for (hook, message) in [
        // As if the disk were full.
        (
            r#"case "$last" in */sound.mp4) echo 'no such luck' >&2; exit 1;; esac"#,
            "no such luck",
        ),
        // The clip is gone once its picture is finished.
        (
            "[ -s .speedy-tmp-*/out.mp4 ] && [ -e a.mp4 ] && mv a.mp4 gone.mp4",
            "Cannot use the picture of a.mp4",
        ),
        // The count of the frames fails as soon as there is a file with sound.
        (
            r#"case "$*" in *count_packets*) [ -e "${last%/*}/sound.mp4" ] && exit 1;; esac"#,
            "ffprobe",
        ),
    ] {
        let dir = clips()?;
        let dir = dir.path();
        std::fs::write(dir.join("out.mp4"), "old")?;
        let run = hooked(dir, hook)?
            .args(["-i", "a.mp4", "-o", "out.mp4", "--stabilize"])
            .output()?;
        let log = stderr(&run);
        assert!(!run.status.success(), "{log}");
        assert!(log.contains(message), "{log}");
        assert_eq!(std::fs::read(dir.join("out.mp4"))?, b"old");
        let names = names(dir)?;
        let kept = names.iter().find(|name| name.starts_with(".speedy-tmp-"));
        let kept = kept.with_context(|| format!("not kept: {log}"))?;
        assert!(log.contains(kept.as_str()), "{log}");
        let kept = speedy_core::get_video_info(dir.join(kept).join("out.mp4"))?;
        assert_eq!((kept.width, kept.has_audio), (128, false));
    }
    Ok(())
}

#[cfg(unix)]
#[test]
fn a_stopped_ffmpeg_says_nothing_about_the_sound() -> Result<()> {
    // It is stopped in the check of the sound, or has too little memory there, or
    // it is stopped when it writes the video. Then the test of the sound fails,
    // but that is not why.
    let check = r#"case "$*" in *0:a:0*framecrc*) kill -TERM $$;; esac"#;
    let memory = r#"case "$*" in *0:a:0*framecrc*) exit 244;; esac"#;
    let write = r#"case "$last $*" in
        */NUL.mp4\ *'[a'*) echo 'no such luck' >&2; exit 1;;
        */NUL.mp4\ *) ;;
        *.mp4\ *'[a'*) exit 255;;
    esac"#;
    // Or the user has no more room on the disk (Linux).
    let quota = write.replace("255", "134");
    for hook in [check, memory, write, &quota] {
        for args in [&["a.mp4", "--stabilize"][..], &["a.mp4", "b.mp4"]] {
            let dir = clips()?;
            let dir = dir.path();
            std::fs::write(dir.join("out.mp4"), "old")?;
            let run = hooked(dir, hook)?
                .args(["-o", "out.mp4", "-i"])
                .args(args)
                .output()?;
            let log = stderr(&run);
            assert!(!run.status.success(), "{log}");
            assert!(log.contains("FFmpeg failed"), "{log}");
            assert_eq!(std::fs::read(dir.join("out.mp4"))?, b"old");
        }
    }
    Ok(())
}

#[cfg(unix)]
#[test]
fn frames_that_cannot_be_counted_are_not_stabilized_in_vain() -> Result<()> {
    let dir = clips()?;
    let run = hooked(dir.path(), r#"case "$*" in *count_packets*) exit 1;; esac"#)?
        .args(["-i", "a.mp4", "-o", "out.mp4", "--stabilize"])
        .output()?;
    let log = stderr(&run);
    assert!(!run.status.success(), "{log}");
    assert!(!log.contains("vidstabtransform"), "{log}");
    Ok(())
}

#[test]
fn a_missing_lut_is_named() -> Result<()> {
    let dir = clips()?;
    let lut = "missing/grade.cube";
    let run = speedy(dir.path(), &["-i", "a.mp4", "-o", "out.mp4", "--lut", lut])?;
    let log = stderr(&run);
    assert!(!run.status.success(), "{log}");
    assert!(log.contains(&format!("Cannot use the LUT {lut}")), "{log}");
    Ok(())
}

/// In a directory that others may write to, they could swap a file there for a
/// link before FFmpeg opens it.
#[cfg(unix)]
#[test]
fn the_output_is_encoded_in_a_private_directory() -> Result<()> {
    let clips = clips()?;
    // FFmpeg gets the path without links, such as macOS has for its temp files.
    let dir = &clips.path().canonicalize()?;
    let out = dir.join("out");
    std::fs::create_dir(&out)?;
    for route in [
        &["a.mp4"][..],
        &["a.mp4", "--stabilize"],
        &["a.mp4", "b.mp4", "--stabilize"],
    ] {
        std::fs::write(out.join("out.mp4"), "old")?;
        // What FFmpeg finds as it starts to write the output.
        let hook = format!(
            "case \"$1 $last\" in -y*'{out}'/*/out.mp4) d=$(dirname \"$last\"); {{ echo \"$last\"; ls -ld \"$d\"; ls -A \"$d\"; }} >'{dir}/seen'; cp '{out}/out.mp4' '{dir}/during';; esac",
            out = out.display(),
            dir = dir.display()
        );
        let run = hooked(dir, &hook)?
            .arg("-i")
            .args(route)
            .args(["-o", "out/out.mp4"])
            .output()?;
        assert!(run.status.success(), "{route:?}: {log}", log = stderr(&run));

        let seen = std::fs::read_to_string(dir.join("seen"))?;
        // The next route has to write its own.
        std::fs::remove_file(dir.join("seen"))?;
        let lines: Vec<_> = seen.lines().collect();
        let [file, listing] = lines[..] else {
            anyhow::bail!("{route:?}: expected an empty directory: {seen}");
        };
        let staging = Path::new(file).parent().unwrap_or(Path::new(""));
        assert_eq!(staging.parent(), Some(out.as_path()), "{route:?}: {seen}");
        assert!(speedy_core::is_output_temp(staging), "{route:?}: {seen}");
        assert!(file.ends_with("/out.mp4"), "{route:?}: {seen}");
        assert!(listing.starts_with("drwx------"), "{route:?}: {seen}");

        // The old output stays until the new one replaces it, and only that is
        // left.
        assert_eq!(std::fs::read(dir.join("during"))?, b"old", "{route:?}");
        std::fs::remove_file(dir.join("during"))?;
        assert!(std::fs::metadata(out.join("out.mp4"))?.len() > 3);
        assert_eq!(names(&out)?, ["out.mp4"], "{route:?}");
    }
    Ok(())
}

/// Counting the frames of a long clip takes a while. The signal goes to speedy
/// alone, as from `kill`, so nothing else ends the `ffprobe`.
#[cfg(unix)]
#[test]
fn an_interrupt_ends_a_running_ffprobe() -> Result<()> {
    use std::time::{Duration, Instant};
    let clips = clips()?;
    let dir = clips.path();
    let (out, started) = (dir.join("out"), dir.join("started"));
    std::fs::create_dir(&out)?;
    // The count of the frames to expect, then that of the encoded ones.
    for counted in ["*/graded_0.mkv", "*/out/*"] {
        let _ = std::fs::remove_file(&started);
        let hook = format!(
            "case \"$*\" in *-count_packets*{counted}) echo $$ >'{started}.new'; mv '{started}.new' '{started}'; exec sleep 20;; esac",
            started = started.display()
        );
        let mut child = hooked(dir, &hook)?
            .args(["-i", "a.mp4", "-o", "out/out.mp4", "--stabilize"])
            .spawn()?;
        while !started.exists() && child.try_wait()?.is_none() {
            std::thread::sleep(Duration::from_millis(10));
        }
        let signalled = Instant::now();
        let kill = format!("kill -INT {pid}", pid = child.id());
        Command::new("sh").args(["-c", &kill]).status()?;
        let status = child.wait()?;
        let took = signalled.elapsed();
        assert!(!status.success(), "{counted}: {status}");
        assert!(took < Duration::from_secs(10), "{counted}: took {took:?}");
        assert_eq!(names(&out)?, [""; 0], "{counted}");
        let probe = std::fs::read_to_string(&started)?;
        let alive = Command::new("sh")
            .args(["-c", &format!("kill -0 {probe}")])
            .output()?;
        assert!(!alive.status.success(), "{counted}: ffprobe still runs");
    }
    Ok(())
}

#[cfg(unix)]
#[test]
fn an_output_that_is_not_a_plain_file_is_refused() -> Result<()> {
    use std::os::unix::fs::symlink;
    let dir = clips()?;
    let dir = dir.path();
    std::fs::write(dir.join("target"), "precious")?;
    symlink("target", dir.join("link.mp4"))?;
    symlink("nowhere", dir.join("dangling.mp4"))?;
    std::fs::create_dir(dir.join("dir.mp4"))?;
    // Opened for reading too, so that a writer does not block.
    ensure!(
        Command::new("mkfifo")
            .arg(dir.join("fifo.mp4"))
            .status()?
            .success()
    );
    let _reader = std::fs::File::options()
        .read(true)
        .write(true)
        .open(dir.join("fifo.mp4"))?;

    let before = names(dir)?;
    for output in ["link.mp4", "dangling.mp4", "dir.mp4", "fifo.mp4"] {
        let run = speedy(dir, &["-i", "a.mp4", "-o", output])?;
        let log = stderr(&run);
        assert!(!run.status.success(), "{output} was accepted");
        assert!(log.contains("not a regular file"), "{output}: {log}");
    }
    assert_eq!(names(dir)?, before);
    assert_eq!(std::fs::read(dir.join("target"))?, b"precious");
    assert!(dir.join("link.mp4").is_symlink());
    Ok(())
}

/// Stands in for another user's 0644 file, which takes root to create: some
/// write bit is set, but not the one that applies to us.
#[cfg(unix)]
#[test]
fn an_output_we_may_not_write_is_refused() -> Result<()> {
    use std::os::unix::fs::PermissionsExt;
    let dir = clips()?;
    let dir = dir.path();
    let out = dir.join("out.mp4");
    std::fs::write(&out, "precious")?;
    std::fs::set_permissions(&out, PermissionsExt::from_mode(0o464))?;
    if std::fs::File::options().write(true).open(&out).is_ok() {
        eprintln!("skipped: root may write any file");
        return Ok(());
    }
    let before = names(dir)?;
    let run = speedy(dir, &["-i", "a.mp4", "-o", "out.mp4"])?;
    let log = stderr(&run);
    assert_eq!(std::fs::read(&out)?, b"precious", "{log}");
    assert!(!run.status.success(), "{log}");
    assert!(log.contains("No write access"), "{log}");
    assert_eq!(names(dir)?, before);
    Ok(())
}

#[test]
fn leftovers_of_killed_runs_are_not_inputs() -> Result<()> {
    let dir = clips()?;
    let dir = dir.path();
    std::fs::create_dir(dir.join("out"))?;
    std::fs::write(dir.join(".speedy-tmp-x7Kq2a.mp4"), "unfinished")?;
    for staging in [".speedy-tmp-b81Zpe", ".speedy-tmp-Qw3rTy.mp4"] {
        std::fs::create_dir(dir.join(staging))?;
        std::fs::write(dir.join(staging).join("out.mp4"), "unfinished")?;
    }
    let run = speedy(dir, &["-i", ".", "-o", "out/out.mp4"])?;
    assert!(run.status.success(), "{log}", log = stderr(&run));
    assert_eq!(names(&dir.join("out"))?, ["out.mp4"]);

    // Nor when named themselves, under whatever name.
    let staging = ".speedy-tmp-b81Zpe";
    std::fs::copy(dir.join("a.mp4"), dir.join(staging).join("out.mp4"))?;
    let dotted = format!("{staging}/.");
    for (from, input) in [("", staging), ("", &dotted), (staging, ".")] {
        let output = dir.join("refused.mp4");
        let run = Command::new(env!("CARGO_BIN_EXE_speedy"))
            .current_dir(dir.join(from))
            .args(["-i", input, "-o"])
            .arg(&output)
            .output()?;
        let log = stderr(&run);
        assert!(!run.status.success(), "{input} in {from:?} was accepted");
        assert!(log.contains("unfinished run"), "{input}: {log}");
        assert!(!output.exists(), "{input}");
    }

    // The file keeps the usual mode, or that of the output it replaces.
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let out = dir.join("out/out.mp4");
        let mode = |path: &Path| Ok::<_, anyhow::Error>(path.metadata()?.permissions().mode());
        assert_eq!(mode(&out)?, mode(&dir.join("a.mp4"))?);
        std::fs::set_permissions(&out, PermissionsExt::from_mode(0o620))?;
        let run = speedy(dir, &["-i", "a.mp4", "-o", "out/out.mp4"])?;
        assert!(run.status.success(), "{log}", log = stderr(&run));
        assert_eq!(mode(&out)? & 0o777, 0o620);
    }
    Ok(())
}

/// With no home or cache directory. Whoever made `$TMPDIR/speedy/luts` must
/// neither get us to write through their links nor choose the LUT.
#[cfg(unix)]
#[test]
fn built_in_lut_ignores_a_planted_shared_cache() -> Result<()> {
    let dir = clips()?;
    let dir = dir.path();
    let tmp = dir.join("tmp");
    let cache = tmp.join("speedy/luts");
    std::fs::create_dir_all(&cache)?;
    std::fs::write(dir.join("victim"), "precious")?;
    let name = "mavic4_pro_dlog_to_rec709.cube";
    std::fs::write(cache.join(name), "theirs")?;
    // `exec` keeps the shell's pid, as in the test above.
    let planted = format!(
        "ln -s '{victim}' \"$TMPDIR/speedy/luts/{name}.$$.tmp\" && exec \"$0\" \"$@\"",
        victim = dir.join("victim").display()
    );
    for route in [&["-i", "a.mp4"][..], &["-i", "a.mp4", "--stabilize"]] {
        let run = Command::new("sh")
            .current_dir(dir)
            .env("TMPDIR", &tmp)
            .env_remove("XDG_CACHE_HOME")
            .env_remove("HOME")
            .env_remove("LOCALAPPDATA")
            .args(["-c", &planted, env!("CARGO_BIN_EXE_speedy")])
            .args(route)
            .args(["-o", "built-in.mp4", "--profile", "d-log"])
            .args(["--output-color", "rec709"])
            .output()?;
        let log = stderr(&run);
        assert!(run.status.success(), "{route:?}: {log}");
        assert_eq!(std::fs::read(dir.join("victim"))?, b"precious", "{route:?}");
        assert_eq!(std::fs::read(cache.join(name))?, b"theirs", "{route:?}");
        assert_eq!(names(&tmp)?, ["speedy"], "{route:?} left temp files");

        // FFmpeg did read our LUT: naming the shipped file gives the same video.
        let shipped = Path::new(env!("CARGO_MANIFEST_DIR")).join("../luts");
        let run = Command::new(env!("CARGO_BIN_EXE_speedy"))
            .current_dir(dir)
            .args(route)
            .args(["-o", "shipped.mp4", "--lut"])
            .arg(shipped.join(name))
            .output()?;
        assert!(run.status.success(), "{log}", log = stderr(&run));
        assert!(
            std::fs::read(dir.join("built-in.mp4"))? == std::fs::read(dir.join("shipped.mp4"))?,
            "{route:?}: the built-in LUT was not applied"
        );
    }
    Ok(())
}
