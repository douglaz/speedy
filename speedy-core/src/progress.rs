//! The progress bar that a terminal shows during a run.

use std::cell::Cell;
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use anyhow::Result;
use indicatif::{ProgressBar, ProgressStyle, WeakProgressBar};

static SHOWN: Mutex<Option<WeakProgressBar>> = Mutex::new(None);

/// Call `print`, which may write lines to the terminal, without leaving parts of
/// the progress bar between them. A logger is the place to use this.
pub fn beside_progress_bar(print: impl FnOnce()) {
    let shown = SHOWN.lock().unwrap_or_else(PoisonError::into_inner).clone();
    match shown.and_then(|bar| bar.upgrade()) {
        Some(bar) => bar.suspend(print),
        None => print(),
    }
}

/// One bar over all the steps of a run, each of which counts the same. It never
/// goes back, and gets to 100% by [`finish`](Self::finish) only. If it is
/// dropped before that, it disappears. It draws on a terminal only.
pub(crate) struct Bar {
    bar: ProgressBar,
    /// Without a percentage, until there is one.
    unknown: ProgressStyle,
    known: ProgressStyle,
    steps: usize,
    begun: Cell<usize>,
}

impl Bar {
    pub fn new(steps: usize) -> Result<Self> {
        let known = "{spinner:.green} [{elapsed_precise}] [{bar:40.cyan/blue}] {pos}% {wide_msg}";
        let bar = Self {
            bar: ProgressBar::new(100),
            unknown: ProgressStyle::with_template(
                "{spinner:.green} [{elapsed_precise}] {wide_msg}",
            )?,
            known: ProgressStyle::with_template(known)?.progress_chars("#>-"),
            steps,
            begun: Cell::new(0),
        };
        bar.restart();
        // A sign of life also while there is nothing to count.
        bar.bar.enable_steady_tick(Duration::from_millis(200));
        *SHOWN.lock().unwrap_or_else(PoisonError::into_inner) = Some(bar.bar.downgrade());
        Ok(bar)
    }

    /// Begin again with the first step.
    pub fn restart(&self) {
        self.begun.set(0);
        self.bar.set_style(self.unknown.clone());
        self.bar.set_position(0);
        self.bar.set_message("Preparing");
    }

    /// Begin the next step, which ends the one before. The result is a callback
    /// for [`FFmpegCommand::execute`](crate::FFmpegCommand::execute).
    pub fn step(&self, name: &str) -> impl Fn(f64, String) + Clone + Send + 'static + use<> {
        let before = self.begun.replace(self.begun.get() + 1) as f64;
        let (bar, known, steps) = (self.bar.clone(), self.known.clone(), self.steps as f64);
        let name = name.to_string();
        let show = move |percent: f64, text: String| {
            let all = (before * 100.0 + percent) / steps;
            let all = (all as u64).min(99);
            if all > bar.position() {
                bar.set_style(known.clone());
                bar.set_position(all);
            }
            bar.set_message(text.replacen("Processing", &name, 1));
        };
        show(0.0, "Processing".to_string());
        show
    }

    pub fn finish(self) {
        self.bar.set_style(self.known);
        self.bar.finish_with_message("Processing complete");
        if !self.bar.is_hidden() {
            // What comes next gets a line of its own.
            eprintln!();
        }
    }
}
