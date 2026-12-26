//! The interrupt flag is shared by the whole process, so these tests have a
//! process of their own, apart from the unit tests.
#![cfg(unix)]

use std::fs::File;
use std::io::{ErrorKind, Write};
use std::process::Command;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;

use anyhow::{Result, ensure};
use speedy_core::{FFmpegCommand, interrupt_flag};

/// The flag flickers, so that it is often set between any two looks at it: a
/// run that decides to stop in one look and to kill FFmpeg in another then
/// returns with FFmpeg still running.
#[test]
fn an_interrupted_run_leaves_no_process_or_thread_behind() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let fifo = dir.path().join("in.y4m");
    ensure!(Command::new("mkfifo").arg(&fifo).status()?.success());

    // Counted to the end, so that a failure tells the two apart.
    let (mut processes_left, mut threads_left) = (0, 0);
    for round in 0..40 {
        let returned = Arc::new(AtomicBool::new(false));
        let signals = thread::spawn({
            let (fifo, returned) = (fifo.clone(), returned.clone());
            move || {
                // Opens once FFmpeg reads the other end, which then hangs.
                let writer = File::options().write(true).open(fifo);
                while !returned.load(Ordering::SeqCst) {
                    interrupt_flag().store(true, Ordering::SeqCst);
                    interrupt_flag().store(false, Ordering::SeqCst);
                }
                writer
            }
        });
        let callback = Arc::new(());
        let held = callback.clone();
        let run = FFmpegCommand::new(&fifo, dir.path().join("out.mkv"))
            .overwrite()
            .execute(move |_, _| drop(held.clone()));
        threads_left += Arc::strong_count(&callback) - 1;
        returned.store(true, Ordering::SeqCst);
        let writer = signals.join();

        assert!(run.is_err(), "round {round}: an interrupted run succeeded");
        let Ok(mut writer) = writer else {
            anyhow::bail!("the signalling thread panicked");
        };
        // With FFmpeg gone nobody reads the FIFO.
        let write = writer
            .as_mut()
            .map(|fifo| fifo.write(b"x").map_err(|e| e.kind()));
        if !matches!(write, Ok(Err(ErrorKind::BrokenPipe))) {
            processes_left += 1;
        }
    }
    assert_eq!((processes_left, threads_left), (0, 0), "processes, threads");
    Ok(())
}
