import Lean
import SpeedyFormal.Atempo
import SpeedyFormal.Timeline
import SpeedyFormal.FilterSafety
import SpeedyFormal.ColorPipeline
import SpeedyFormal.FixedPaths
import SpeedyFormal.FixedFilters
import SpeedyFormal.FixedWarnings
import SpeedyFormal.FixedSpeed
import SpeedyFormal.FfmpegStdin
import SpeedyFormal.RateControl
import SpeedyFormal.InodeFs
import SpeedyFormal.LutCache
import SpeedyFormal.AtomicOutput

/-!
# Axiom audit

`#audit_package` walks every declaration of every `SpeedyFormal.*` module and fails the build if
one depends on an axiom other than `propext`, `Classical.choice` and `Quot.sound`. `sorry`,
`admit`, `native_decide` and hand-written axioms all show up as a forbidden axiom. It also rejects
`unsafe` and `partial` declarations, a walk that is not exactly the modules in `expected` (the walk
is over the modules imported here, directly or not; this file itself is not in it), and a missing
headline theorem: `#require_theorems` checks that each name in `openDefects` and `v2Targets` is a
theorem of this package with no other axiom.

The compiler emits an `unsafe` twin `f._unsafe_rec` for each recursive `f`. The kernel does not let
a theorem mention an unsafe constant, so only the `unsafe` test skips these names; their axioms are
still collected. Since Lean 4.36 it also emits an `unsafe` twin `T.ctorIdx._impl` for many inductive
types `T`, which reads the constructor's number from memory with `getObjTagNat`. It is skipped in the
same way, only if that call on its last argument is all it does.
-/

open Lean Elab Command

namespace Speedy.Audit

def allowed : List Name := [``propext, ``Classical.choice, ``Quot.sound]

/-- Every module with content. A new module must be added here and imported above: this file sees
only what it imports, so a module in neither place goes unnoticed. -/
def expected : List Name :=
  [`SpeedyFormal.Atempo, `SpeedyFormal.Timeline, `SpeedyFormal.FilterSafety,
    `SpeedyFormal.ColorPipeline, `SpeedyFormal.FixedPaths, `SpeedyFormal.FixedFilters,
    `SpeedyFormal.FixedWarnings, `SpeedyFormal.FixedSpeed, `SpeedyFormal.FfmpegStdin,
    `SpeedyFormal.RateControl, `SpeedyFormal.InodeFs, `SpeedyFormal.LutCache,
    `SpeedyFormal.AtomicOutput]

def isCompilerAux : Name → Bool
  | .str _ s => s == "_unsafe_rec"
  | _ => false

def isCtorIdxImpl (env : Environment) (info : ConstantInfo) : Bool :=
  match info.name, info with
  | .str (.str t "ctorIdx") "_impl", .defnInfo d =>
    (env.find? t matches some (.inductInfo _)) &&
      (d.value.getLambdaBody matches .app (.app (.const `getObjTagNat _) _) (.bvar 0))
  | _, _ => false

elab "#audit_package" : command => do
  let env ← getEnv
  let mut decls : Nat := 0
  let mut thms : Nat := 0
  let mut mods : List Name := []
  let mut bad : Array MessageData := #[]
  for (modName, data) in env.header.moduleNames.zip env.header.moduleData do
    unless (`SpeedyFormal).isPrefixOf modName do continue
    mods := modName :: mods
    for name in data.constNames do
      let some info := env.find? name | continue
      decls := decls + 1
      if info.isTheorem then thms := thms + 1
      if (info.isUnsafe || info.isPartial) && !isCompilerAux name && !isCtorIdxImpl env info then
        bad := bad.push m!"{name}: unsafe or partial"
      let forbidden := (← collectAxioms name).filter fun a => !allowed.contains a
      unless forbidden.isEmpty do bad := bad.push m!"{name}: {forbidden.toList}"
  unless mods.length = expected.length && expected.all mods.contains do
    throwError "audit covered {mods}, expected {expected}"
  if thms < 200 then throwError "audit saw only {thms} theorems"
  unless bad.isEmpty do
    throwError "axiom audit failed:{indentD (MessageData.joinSep bad.toList Format.line)}"
  logInfo m!"axiom audit passed: {decls} declarations, {thms} theorems, {mods.length} modules; axioms ⊆ {allowed}"

#audit_package

/-! Per-theorem listing for the headline results. -/

#print axioms Speedy.Atempo.atempo_sound
#print axioms Speedy.Atempo.atempo_factors_in_range
#print axioms Speedy.Atempo.atempo_prod_eq
#print axioms Speedy.Atempo.atempo_unit
#print axioms Speedy.Atempo.atempo_minimal
#print axioms Speedy.Atempo.atempo_terminates
#print axioms Speedy.Atempo.atempo_terminates_within
#print axioms Speedy.Atempo.atempo_diverges_of_nonpos
#print axioms Speedy.Atempo.validated_speed_terminates
#print axioms Speedy.Atempo.atempo_factors_f64
#print axioms Speedy.Timeline.output_pts_strictly_increasing
#print axioms Speedy.Timeline.timeline_no_overlap
#print axioms Speedy.Timeline.timeline_gapless
#print axioms Speedy.Timeline.timeline_duration_conservation
#print axioms Speedy.Timeline.stitch_then_speed_eq_speed_then_stitch
#print axioms Speedy.Timeline.audio_video_duration_parity
#print axioms Speedy.Timeline.stitched_audio_video_parity
#print axioms Speedy.Timeline.av_in_sync_iff
#print axioms Speedy.Timeline.per_segment_resample_drift
#print axioms Speedy.Filter.escape_no_unescaped_delim
#print axioms Speedy.Filter.chain_nodes_exact
#print axioms Speedy.Filter.filterQuote_roundtrip
#print axioms Speedy.Filter.sdr_colon_truncates
#print axioms Speedy.Paths.output_never_overwrites_input
#print axioms Speedy.Paths.rust_alias_destroys_input
#print axioms Speedy.Paths.rust_stabilize_in_place_destroys_input
#print axioms Speedy.Color.color_pipeline_unique
#print axioms Speedy.Color.hdr_chain_well_formed
#print axioms Speedy.Color.hdr_no_double_transform
#print axioms Speedy.Color.contrast_is_pivoted_gain
#print axioms Speedy.Color.dehaze_options_in_range

/-! Fixed branch. -/

#print axioms Speedy.FixedPaths.fixed_output_never_overwrites_input
#print axioms Speedy.FixedPaths.fixed_cli_never_overwrites_input
#print axioms Speedy.FixedPaths.fixed_run_changes_only_output
#print axioms Speedy.FixedPaths.fixed_guard_refusal_is_justified
#print axioms Speedy.FixedPaths.fixed_guard_refuses_every_alias
#print axioms Speedy.FixedPaths.toctou_swap_hits_input
#print axioms Speedy.FixedPaths.fixed_temp_dir_never_hits_existing_file
#print axioms Speedy.FixedPaths.stabilized_run_exists
#print axioms Speedy.FixedPaths.fixed_rerun_on_output_dir_refused
#print axioms Speedy.FixedFilters.selective_color_sound
#print axioms Speedy.FixedFilters.selective_color_valid_iff
#print axioms Speedy.FixedFilters.fixed_lut_escape_safe
#print axioms Speedy.FixedFilters.fixed_input_name_is_not_a_url
#print axioms Speedy.FixedWarnings.all_log_profiles_handled
#print axioms Speedy.FixedWarnings.fixed_unconverted_iff_warned
#print axioms Speedy.FixedWarnings.fixed_dropped_audio_iff_warned
#print axioms Speedy.FixedSpeed.fixed_speed_always_terminates
#print axioms Speedy.FixedSpeed.fixed_speed_terminates_within_f64
#print axioms Speedy.FixedSpeed.fixed_speed_sound

/-! Open defects of `5630049`, and requirements for the v2 pass. The Rust
has changed since, but was not read against them. -/

/-- Facts about models of the code at `5630049`. -/
def openDefects : List Name :=
  [`Speedy.Stdin.rust_stdin_q_truncates_silently,
    `Speedy.Stdin.rust_silent_truncation_needs_q,
    `Speedy.Stdin.rust_file_list_on_stdin_truncates,
    `Speedy.Stdin.rust_launches_inheriting_stdin,
    `Speedy.Stdin.rust_frame_check_misses_truncated_grade,
    `Speedy.Stdin.rust_truncated_detection_is_accepted,
    `Speedy.Rate.rust_bitrate_always_emits_both,
    `Speedy.Rate.rust_bitrate_is_ignored,
    `Speedy.Rate.rust_never_average_bitrate,
    `Speedy.Rate.rust_bitrate_40_gives_crf_23,
    `Speedy.Rate.hardware_encoders_are_unmeasured,
    `Speedy.LutCache.rust_cache_is_shared_tmp_iff,
    `Speedy.LutCache.rust_planted_link_clobbers_user_file,
    `Speedy.LutCache.rust_checked_lut_is_swapped_before_ffmpeg_reads,
    `Speedy.AtomicOutput.rust_output_is_last_attempt,
    `Speedy.AtomicOutput.rust_failed_encode_destroys_previous_output,
    `Speedy.AtomicOutput.rust_failed_encode_leaves_partial_output]

/-- Properties of the v2 designs, and what those designs depend on. Nothing here is about code that
exists. -/
def v2Targets : List Name :=
  [`Speedy.Stdin.v2_child_cannot_see_stdin,
    `Speedy.Stdin.v2_exit_zero_means_complete,
    `Speedy.Stdin.v2_stabilised_success_is_complete,
    `Speedy.Rate.v2_at_most_one_rate_mode,
    `Speedy.Rate.v2_rate_matches_request,
    `Speedy.Rate.v2_encoder_obeys_request,
    `Speedy.Rate.v2_refusal_iff,
    `Speedy.Rate.v2_every_stabilised_pass_has_one_mode,
    `Speedy.Rate.builder_only_fix_drops_explicit_quality,
    `Speedy.LutCache.v2_private_dir_lut_is_ours,
    `Speedy.LutCache.v2_named_temp_file_lut_is_ours,
    `Speedy.LutCache.v2_planted_name_is_not_free,
    `Speedy.LutCache.v2_private_dir_start_exists,
    `Speedy.LutCache.v2_needs_sticky_or_private_parent,
    `Speedy.LutCache.v2_handle_must_outlive_ffmpeg,
    `Speedy.AtomicOutput.v2_temp_is_neither_input_nor_output,
    `Speedy.AtomicOutput.v2_failed_run_changes_nothing,
    `Speedy.AtomicOutput.v2_failed_rename_changes_nothing,
    `Speedy.AtomicOutput.dir_output_exists,
    `Speedy.AtomicOutput.v2_success_only_adds_output,
    `Speedy.AtomicOutput.v2_interrupted_output_is_old_or_complete,
    `Speedy.AtomicOutput.v2_input_is_never_overwritten,
    `Speedy.AtomicOutput.v2_output_swap_cannot_hit_input,
    `Speedy.AtomicOutput.v2_renamed_input_loses_its_last_name,
    `Speedy.AtomicOutput.v2_still_needs_the_input_check,
    `Speedy.AtomicOutput.v2_killed_run_leaves_temp,
    `Speedy.AtomicOutput.v2_leftover_temp_is_taken_for_a_clip,
    `Speedy.AtomicOutput.v2_rename_replaces_an_output_symlink,
    `Speedy.AtomicOutput.v2_run_is_all_or_nothing,
    `Speedy.AtomicOutput.atomic_rename_alone_publishes_truncated_clip,
    `Speedy.AtomicOutput.start_exists]

elab "#require_theorems" : command => do
  let env ← getEnv
  let mut bad : Array MessageData := #[]
  for name in openDefects ++ v2Targets do
    match env.find? name with
    | none => bad := bad.push m!"{name}: missing"
    | some info =>
      unless info.isTheorem do bad := bad.push m!"{name}: not a theorem"
      let forbidden := (← collectAxioms name).filter fun a => !allowed.contains a
      unless forbidden.isEmpty do bad := bad.push m!"{name}: {forbidden.toList}"
  unless bad.isEmpty do
    throwError "required theorems:{indentD (MessageData.joinSep bad.toList Format.line)}"
  logInfo m!"required theorems present: {openDefects.length} on 5630049, {v2Targets.length} for v2"

#require_theorems

end Speedy.Audit
