# Formal model against the Rust code

Two commits are modelled:

- **base** `abf8884`, where the findings were made: `Atempo`, `Timeline`, `FilterSafety`,
  `ColorPipeline`;
- **fixed** `5630049`, which this branch builds on: `FixedPaths`, `FixedFilters`, `FixedWarnings`,
  `FixedSpeed`, and for the defects still open there, `FfmpegStdin` (17), `RateControl` (18),
  `LutCache` (16) and `AtomicOutput` (19).

**The last four modules also state requirements for a Rust "v2" pass.** Theorems named `rust_*` are
about models of `5630049`. Theorems named `v2_*` are about a design, not about any code. The Rust was
changed for findings 7, 12 to 14 and 16 to 19 after `5630049`, and Rust tests cover the changes, but
the new code has not been modelled or read against the `v2_*` theorems. The table therefore says
"Changed, not proved" for them. See "Requirements for v2".

`vp.rs` is `speedy-core/src/video_processor.rs`, `fw.rs` is `speedy-core/src/ffmpeg_wrapper.rs`.
Line numbers are from the fixed commit unless a line says "base".

"Closed" means that a theorem about a model of the fixed code rules the defect out, under the
assumptions listed below. The models were written by reading the Rust; nothing links them to it
mechanically. The Rust tests of the fixed commit were read, not run, for this audit.

## Findings

| # | Sev. | Finding (on the base commit) | Fixed branch | Theorem |
|---|---|---|---|---|
| 1 | P0 | `--stabilize` with the output equal to an input replaces the source clip | **Closed** | `fixed_output_never_overwrites_input` |
| 2 | P1 | An output that is another name for an input replaces the source clip | **Closed** | `fixed_output_never_overwrites_input`, `fixed_guard_refuses_every_alias` |
| 3 | P1 | `--selective-color` as documented, and the `portrait` preset, always fail | **Closed** | `selective_color_sound`, `selective_color_valid_iff` |
| 4 | P1 | V-Log and F-Log footage is never converted, and no warning is logged | **Closed** | `all_log_profiles_handled`, `fixed_unconverted_iff_warned` |
| 5 | P1 | Stabilisation temp directory is predictable and accepted if it already exists | **Closed** | `fixed_temp_dir_never_hits_existing_file` |
| 6 | P2 | Rec.709 LUT names with `:`, `'` or `\` are misread | **Closed** | `fixed_lut_escape_safe` |
| 7 | P2 | Audio drifts from video when the two streams start at different times | Changed, not proved | `av_start_offset_drift` |
| 8 | P2 | Running twice on a directory that holds the output stitches the old output back in | **Closed** (refused) | `fixed_rerun_on_output_dir_refused` |
| 9 | P2 | Relative input names containing `:` are rejected | **Closed** | `fixed_input_name_is_not_a_url` |
| 10 | P2 | `FFmpegCommand::speed` never returns for speeds ≤ 0 or infinity | **Closed** | `fixed_speed_always_terminates` |
| 11 | P2 | Stabilising one clip drops its audio without a warning | **Closed** | `fixed_dropped_audio_iff_warned` |
| 12 | P2 | The progress bar is wrong by the speed factor | Changed, not proved | `rust_progress_ratio_at_end` |
| 13 | P3 | `--curves` text goes into the filtergraph unquoted | Changed, not proved | `curves_injects_hflip` |
| 14 | P3 | `filter_quote` loses spaces at the ends of a file name | Changed, not proved | `filterQuote_edge_space_lost` |
| 15 | P3 | Stitch-and-stabilise can be up to one frame per clip longer or shorter | Open | `per_segment_resample_drift` |
| 16 | P1 | New, by reading: the built-in LUT cache falls back to a shared, predictable directory | Changed, not proved | `rust_planted_link_clobbers_user_file`, `rust_checked_lut_is_swapped_before_ffmpeg_reads` |
| 17 | P1* | FFmpeg reads speedy's standard input; a `q` there truncates the output, with exit status 0 | Changed, not proved | `rust_stdin_q_truncates_silently` |
| 18 | P1* | `--bitrate` also sends `-crf`; with H.264 and H.265 it has no effect | Changed, not proved | `rust_bitrate_always_emits_both`, `rust_bitrate_is_ignored` |
| 19 | P1* | A run that fails or is interrupted after FFmpeg has opened the output leaves a partial output, or destroys the previous one | Changed, not proved | `rust_failed_encode_destroys_previous_output` |

\* Severity proposed by this audit, not yet confirmed. All three were already on the base commit
and were found later.

## Closed findings: what is proved

### 1, 2 and 8. The output is never an input

`ensure_output_is_not_an_input` (`vp.rs:591-612`) runs before any FFmpeg call (`vp.rs:508`). If the
output is an existing regular file, it is compared with every input by device and inode.

- `fixed_output_never_overwrites_input`: for one clip or several, stabilised or not, with any number
  of retries, failed encodes and early stops, no step of the run changes the contents of a regular
  file that an input led to. "Led to" covers any mix of `.`, `..`, symlinks and hard links.
- `fixed_cli_never_overwrites_input`: the same for videos found through a directory argument.
- `fixed_guard_refuses_every_alias`: the guard evaluated on a computed path walk over the file tree
  of the Rust test, for direct, `./`, `..`, hard-link, symlink and absolute names, with single,
  stitched and directory inputs.
- `fixed_guard_refusal_is_justified`, `fixed_guard_accepts_new_output`: it refuses nothing harmless.
- `stabOps_targets`: every file the stabilised route writes or removes is the output or is inside the
  run's own temp directory.
- `stabilized_run_exists`: the theorem is not vacuous on the stabilised route.

**The remaining assumption** is `Quiet` in `FixedPaths.lean`. From the check until the last write,
no other process may

1. make the output path, or a path inside the run's temp directory, lead to an input file it did not
   lead to at the check (retarget a symlink, or rename or hard-link the source over that name);
2. remove the last name of an input file, which would free its inode number for reuse.

Everything else other processes do is allowed. The first condition cannot be dropped:
`toctou_swap_hits_input` builds the overwrite from a single such swap, and `hit_iff_target_resolves`
shows that what the path leads to at the open is all that matters. A write to a new temporary name
followed by a rename closes the race for a symlink or hard link put under the output name, but not
for an input renamed over it (see 19 under "Requirements for v2").

Also assumed: the file system reports the same device and inode for the same file. Some network,
FUSE and overlay file systems do not.

The guard covers regular files. An output that is a device or FIFO passes even when it is also the
input (`guard_skips_non_regular`).

### 3. Selective color

`validate_selective_color` (`vp.rs:1135-1153`) runs for every Rec.709 configuration, presets
included; `FFmpegCommand::selective_color` (`fw.rs:417-425`) then rewrites the text.

- `selective_color_valid_iff`: the validator accepts exactly the non-empty comma lists of
  `range=c:m:y:k` with a known range and four numbers from -1 to 1. Everything else is rejected.
- `selective_color_sound`: for each accepted text, the emitted filter has no unprotected `[ ] , ;`
  and the option parser reads back one option per range with exactly the four values.
- `documented_examples_emitted`: the README example and the `portrait` value, character by character.

"From -1 to 1" is after rounding to `f32`, so a decimal up to `1 + 2^-24` counts as 1. The builder
method on its own does not validate: `builder_without_validation_injects` shows `reds=0';hflip`
ending the filter early. That needs a library caller who bypasses `VideoProcessor` (P3).

### 4. Log profiles

`all_log_profiles_handled`: S-Log, C-Log, V-Log and F-Log each have a LUT path. If the file exists it
is applied and the picture reaches Rec.709 with no warning; if not, the picture is left alone and the
warning is logged. `fixed_unconverted_iff_warned` extends this to every input: footage is left
unconverted if and only if a warning was logged. That includes D-Log when the built-in LUT cannot be
written to the cache.

### 5. Temp directory

`tempfile` makes the directory with an exclusive `mkdir`, mode 0700 and a random name
(`vp.rs:948-952`). `fixed_temp_dir_never_hits_existing_file`: no file that existed before the run is
written through it, whoever planted what. `base_temp_dir_follows_planted_link` is the old behaviour.
Mode 0700 is what makes `Quiet` reasonable for paths inside the directory; the model does not derive
it. Finding 16 is a different directory.

### 6 and 9. File names

- `fixed_lut_escape_safe`: `lut3d` now uses `filter_quote`. For every name the filter ends where
  speedy ends it, and for every name without a space at either end the option parser receives exactly
  that name.
- `fixed_input_name_is_not_a_url`: every probed path is absolute, and FFmpeg's protocol test never
  matches a name that starts with `/`. If the working directory cannot be read, `absolutize` returns
  the name unchanged and the theorem does not apply.

### 10. Speed

`fixed_speed_always_terminates` covers every rational, NaN and both infinities.
`fixed_speed_terminates_within_f64` gives one bound for all of `f64`: 1074 tests per loop.
`fixed_speed_sound` and `fixedChain_eq_base` show that usable speeds still get the same legal,
exact and shortest chain as before.

### 11. Audio warning

`fixed_dropped_audio_iff_warned`: on both routes the warning is logged exactly when some clip had
sound and the route drops it.

## Findings not closed

All of this describes `5630049`. Finding 15 is still open. The Rust has changed since for the
others.

- **7 (P2).** `setpts=PTS/r` scales the video's start time; `atempo` keeps the audio's (`fw.rs:224`,
  `:237-246`). Audio that starts `o` seconds after video stays off by `o * (1 - 1/r)` for the whole
  clip. Measured on the base commit with `o` about 1 s: at speed 2, audio started at 0.954 s where
  0.488 s was due. Camera files usually have offsets of a few milliseconds. Fix: rebase both streams
  before retiming.
- **12 (P2).** The total is source time and FFmpeg's `time=` is output time (`vp.rs:631`, `:668`;
  `fw.rs:664-700`). A 10x speed-up ends at 10%, and a 0.5x slow-down shows "Processing complete!"
  halfway. Fix: divide the total by the speed.
- **13 (P3).** `--curves 'preset=lighter,hflip'` also flips the picture (`fw.rs:382-386`). The text
  comes from the person running the command, so this matters only if speedy is put behind a service.
- **14 (P3).** The option parser trims spaces at the ends of a value because the graph parser has
  already removed the quotes (`color.rs:204-222`). Fix: also escape a leading and a trailing space.
- **15 (P3).** Each stabilised clip is rounded to whole frames separately (`vp.rs:963-997`), so a
  stitch of `N` clips can be off by `N / fps`.
- **16 (P1, needs an unusual environment; not reproduced).** Already on the base commit. With
  `XDG_CACHE_HOME`, `HOME` and `LOCALAPPDATA` all unset or empty (`rust_cache_is_shared_tmp_iff`),
  `user_cache_dir` is the system temp directory (`vp.rs:1111-1121`). `embedded_lut`
  (`vp.rs:1084-1107`) then uses `<tmp>/speedy/luts`, whoever made it. Two attacks, both from another
  local user without any rights to this user's files:
  - *Writing:* a link planted as `<name>.<pid>.tmp` makes speedy replace a file of its own user with
    the LUT's text (`rust_planted_link_clobbers_user_file`; `planted_is_reachable` shows that the
    other user can set this up).
  - *Reading:* the file has the right contents when speedy compares it, and others when FFmpeg opens
    it. The comparison does not help (`rust_checked_lut_is_swapped_before_ffmpeg_reads`).

  It needs a shared machine, a D-Log or D-Log M input on the Rec.709 route, and those variables
  unset, as in some services. Linux's `protected_symlinks` covers only links that sit directly in a
  sticky world-writable directory; these sit in the attacker's own.
- **17 (P1\*).** `execute` uses `spawn` (`fw.rs:636-652`), and `stabilize::detect` and
  `stabilize::concat` use `status` (`stabilize.rs:124-133`, `:236-255`). None sets `stdin`, so FFmpeg
  polls speedy's own (`rust_launches_inheriting_stdin`). A `q` finalises a valid, short file and exits
  with 0. No terminal is needed: in `while read f; do speedy -i "$f" ...; done < list`, FFmpeg eats
  the list until it meets a `q` in a file name (`rust_file_list_on_stdin_truncates`). The frame-count
  check of the stabilised route compares against the graded intermediate, so it accepts a grade that
  was itself cut (`rust_frame_check_misses_truncated_grade`) and cannot see a cut detection pass
  (`rust_truncated_detection_is_accepted`).
- **18 (P1\*).** `plan` and `transform` always call `quality(effective_quality())` and add the
  bitrate, and the builder writes both (`vp.rs:661`, `:673`; `stabilize.rs:181`, `:188`;
  `fw.rs:602-608`). libx264 and libx265 let `-crf` win: `--bitrate 40` gives the same encode as no
  flag. VP9 and AV1 treat the bitrate as a cap. ProRes uses neither. No encoder in the modelled
  table (those five) ever gets a plain average bitrate (`rust_never_average_bitrate`). `codec()`
  passes any other name straight through (`vp.rs:167-180`), such as `h264_nvenc` or `hevc_vaapi`.
  Those get both flags too, but what they do with them was not measured
  (`hardware_encoders_are_unmeasured`). The `instagram`, `youtube` and `tiktok` presets set both, so
  their bitrates have never applied. Existing tests pin the double flags
  (`sdr_preset_argv_unchanged`, `sdr_x265_argv_unchanged`,
  `hdr_accepts_explicit_software_hevc_and_non_colour_flags` in `speedy-cli/src/main.rs`).
- **19 (P1\*).** Every route ends with `ffmpeg -y` on the output path (`vp.rs:573`,
  `stabilize.rs:193`, `:255`). Once that FFmpeg has opened the output, a failure leaves what the
  last attempt wrote (`rust_output_is_last_attempt`): an unfinished MP4 has no index and does not
  open. There is no `--force`; an existing output is always replaced, so such a failure loses the
  good file. Earlier failures leave the old file intact: refused options, probing, and on the
  stabilised route the grade and detection passes, which write to the temp directory
  (`vp.rs:972-987`). When stitching, only the final `concat` opens the output.

## Requirements for v2

Each theorem says what a design gives, if the Rust follows it. The Rust now has code for all four
parts, but **nobody has checked it against these theorems**. "Today" below means `5630049`. Known
differences from the design:

- The temporary output is a file in a private directory next to the output, not a file of its own.
- An output that is a link, a device or a playlist is refused, not resolved or written directly.
- On Unix the new file gets the mode and group of the one it replaces, and on Linux its access list.
  If that fails, only its owner may open it.
- If the finished file cannot be moved to the output, it is kept and the error names it, so
  `v2_failed_run_changes_nothing` does not describe that case.
- Ctrl-C and SIGTERM stop a running FFmpeg and clean up. A signal after the last look at the flag does
  not stop the rename. A killed run leaves its temporary directory.

### 17. `Stdio::null()` on `execute`, `detect` and `concat`

- `v2_exit_zero_means_complete`: exit status 0 means every frame is in the output, whatever is on
  speedy's standard input, and the caller's input is left alone.
- `v2_stabilised_success_is_complete`: the same for the stabilised route with one clip, detection
  included. Stitching is not composed: that each clip is complete follows, but no theorem joins the
  clips through the final `concat`.
- `v2_child_cannot_see_stdin`: also covers FFmpeg's `c` and `C` commands, which change filters.

### 18. One rate mode per run

- `v2_at_most_one_rate_mode`: an accepted command has `-crf`, or `-b:v`, or neither.
- `v2_rate_matches_request`: it is the one the user asked for, over any preset, for every encoder.
- `v2_encoder_obeys_request`: an encoder in the modelled table acts on it. Any other name that
  `codec()` passes through, NVENC and other hardware encoders included, gets `-b:v` for `--bitrate`
  with an unmeasured effect.
- `v2_refusal_iff`: a run is refused only for both flags at once, or a flag ruled out for the
  encoder (`--quality` or `--bitrate` with ProRes, `--quality` with an encoder not in the table,
  `--bitrate 0`, which FFmpeg reads as unset). Refusing rather than warning is a choice, not a
  consequence. The table (`takes`) lists only encoders that were measured. Others that accept
  `-crf`, such as libsvtav1, have to be added to it, or `--quality` would be refused for them.
- `v2_every_stabilised_pass_has_one_mode`: the graded intermediate stays a CRF encode.

The choice has to be made where the flags are still known to be explicit. "Leave out `-crf` when a
bitrate is set" in the builder drops the quality in `--preset youtube --quality 20`
(`builder_only_fix_drops_explicit_quality`). Each preset has to pick one mode; which one is a product
decision, because either choice changes what the three presets above are said to do.

### 16. A private directory or file per run

- `v2_private_dir_lut_is_ours` (`TempDir`, 0700) and `v2_named_temp_file_lut_is_ours`
  (`NamedTempFile`, 0600): no existing file or name is changed, and FFmpeg reads exactly the built-in
  LUT, with other users acting at every point. Both take the new name to be free, which the
  exclusive create ensures. Unlike finding 5, this is derived from ownership and the sticky bit, not
  assumed.

It holds only if:

- the path to the temp directory can be trusted. The theorems start at the directory `TMPDIR` led
  to. Every directory above it has to belong to root or to this user, and be sticky or not writable
  by others, or they can move the whole temp directory aside. This is assumed, not proved or
  checked;
- the temp directory is sticky or private (`v2_needs_sticky_or_private_parent`);
- the temp handle lives until FFmpeg has exited (`v2_handle_must_outlive_ffmpeg`). `get_profile_lut`
  returns a bare `PathBuf`, so a `TempDir` made there would be gone before FFmpeg starts.

### 19. Temporary sibling, then rename

The theorems marked † assume that the output is a regular file or absent (`RegularOrAbsent`). The
others hold for any output the model has, a directory or symlink included.

- `v2_failed_run_changes_nothing`: after a handled failure the file system is exactly what it was.
- `v2_failed_rename_changes_nothing`: the same when the rename fails because the output is a
  directory.
- `v2_interrupted_output_is_old_or_complete` †: killed at any step, the output is as before, or
  complete.
- `v2_success_only_adds_output` †: on success the only change is the new output; no temporary is
  left.
- `v2_input_is_never_overwritten`: no existing file changes contents and no name but the output's
  changes, with the temporary file next to the input.
- `v2_output_swap_cannot_hit_input`: others may make the output name a symlink or a hard link to an
  input mid-run, and the run still never changes the bytes of the input's inode. That closes the
  symlink and hard-link overwrites that `toctou_swap_hits_input` shows for `5630049`.
- `v2_run_is_all_or_nothing` †: with 17, a run publishes the whole encode or changes nothing.

What the design needs, or does not give:

- **Still assumed: no other process renames an input over the output path after the check.** The
  output name is then the input's only name, and the run's rename takes it away
  (`v2_renamed_input_loses_its_last_name` †). `InodeFs` has no link counts, so in the model the
  bytes stay behind without a name; a real file system frees them.
- **17 has to land first or together.** On its own, the rename publishes a truncated clip over a good
  one (`atomic_rename_alone_publishes_truncated_clip` †).
- The same-file check stays: a rename over an input still replaces it
  (`v2_still_needs_the_input_check` †).
- Clean-up needs a live process (`v2_killed_run_leaves_temp`). Rust runs no destructors on Ctrl-C.
- The temporary name must keep the output's extension, from which FFmpeg picks the container. A
  leftover is then taken for a clip by the next directory input, so `resolve_inputs` has to skip the
  prefix (`v2_leftover_temp_is_taken_for_a_clip`).
- A rename replaces an output symlink; today the link is written through. Resolve the output first
  (`v2_rename_replaces_an_output_symlink`).
- Devices and FIFOs are not in the model. The guard lets them through; v2 must refuse them or write
  to them directly, never rename over them.
- The output's directory must be writable. Today, replacing an existing output needs write
  permission on the file only. In a sticky directory the rename also needs the user to own the old
  output or the directory. Not modelled.
- A rename breaks hard links. Today a second name of the output shows the new encode; after v2 it
  keeps the old one.
- The random name must differ from the output's (`Start.ne`), and all retries share one temporary.
- The published file is the temporary's inode, so it keeps that file's mode. `NamedTempFile` makes it
  0600; an ordinary output is 0644 under the usual umask. Not modelled.
- Interruption means process death. Surviving a power cut also needs an `fsync` before the rename.

## What each invariant says about `5630049`

| Invariant | Status |
|---|---|
| Every `atempo` factor is in `[0.5, 2.0]`, and the chain is exact and shortest | Holds |
| The `atempo` loops terminate | Holds for every input to the public builder |
| Output timestamps strictly increase; no gaps or overlaps at cuts | Holds for the arithmetic speedy requests from `concat` and `setpts` |
| Output duration is `sum(duration / speed)` | Holds, up to one frame of rounding (finding 15 when stabilising) |
| Audio and video stay in sync | Holds for one clip whose streams start together (finding 7); changed since, not proved |
| Common canvas never upscales | Holds (`target_never_upscales`) |
| A value cannot add a filter | Holds for LUT names and `--selective-color`; not for `--curves` (finding 13); changed since, not proved |
| Output never overwrites an input | Holds for regular files, under `Quiet` |
| Exit status 0 means the whole clip was encoded | Fails (finding 17); changed since, not proved |
| At most one rate-control mode, the one asked for | Fails (finding 18); changed since, not proved |
| No other user can redirect a LUT write or change the LUT used | Fails when the cache is the shared temp directory (finding 16); changed since, not proved |
| A failed run leaves the output path as it was | Fails (finding 19); changed since, not proved |
| Footage is never left in camera log without a warning | Holds |
| One well-formed colour chain per accepted configuration, no double LUT | Holds |
| HDR filter options stay in FFmpeg's ranges | Holds for the whole accepted parameter box |

## Limits of the model

- The FFmpeg side (`av_get_token`, the option reader, the protocol test, the `selectivecolor` value
  format) is hand-written. The tokenizer's predictions for the names in finding 6 matched FFmpeg
  9.0.2 on the base commit; the option reader and protocol test were not compared separately.
- `FixedPaths` covers the files FFmpeg and `stabilize.rs` write. It leaves out the LUT cache write
  (`LutCache` has it), creation of the output's parent directory, and removal of the temp directory.
- `FfmpegStdin` and `RateControl` rest on measurements with FFmpeg 9.0.2 on short synthetic clips, not
  on its source. With a `q` on standard input and exit status 0: 92 of 1200 frames (x264), 27531 of
  360000 (`-c copy` concat), and a `.trf` of 656 bytes instead of 9624 (`vidstabdetect`). A short
  concat finished before the first poll. For x264 and x265 the stream with `-crf 23 -b:v 1M` was
  identical to the one with `-crf 23`. Hardware encoders were not measured, and `effect` says nothing
  about them.
- `InodeFs` has owners, one write bit for others, the sticky bit and symlinks. It leaves out groups,
  ACLs, link counts, mounts, and other processes of the same user or root.
- `LutCache` is about the LUTs compiled into the binary. A `luts/` folder in the working directory
  still comes first (`vp.rs:452-456`), so running speedy in a directory others can write to lets them
  choose the LUT, before and after v2.
- Timeline values are rationals. FFmpeg evaluates `setpts` in `f64` and rounds to the stream time
  base, and `atempo` works in windows, so real durations differ slightly.
- Filter pixel semantics (LUT contents, OCIO transforms) are typed steps, not computed.
- speedy has no trims, speed ramps or per-clip speeds. `Timeline.lean` proves the general case; the
  code uses only whole clips at one speed.

## Build

Lean 4.37.1, no dependencies. From `formal/`: `lake build --wfail`, as CI does for every change of
this folder. `SpeedyFormal/AxiomAudit.lean` fails the
build if

- a declaration in a `SpeedyFormal.*` module it imports, directly or not, uses an axiom other than
  `propext`, `Classical.choice` and `Quot.sound`, or is `unsafe` or `partial`, except for the `unsafe`
  twins that the compiler makes of recursive functions and of `T.ctorIdx`;
- those modules are not exactly the ones in its list `expected`;
- a theorem named in its lists `openDefects` and `v2Targets` is missing.

It compares its imports with `expected`, not with the files on disk: a new module that is added to
neither is not audited, and nothing reports it. The audit module does not check itself.
