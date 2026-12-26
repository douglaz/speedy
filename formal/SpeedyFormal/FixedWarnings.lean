import SpeedyFormal.FilterSafety
import SpeedyFormal.ColorPipeline

/-!
# LUT lookup and warnings on the fixed branch

Models, at `5630049`, `get_profile_lut`, `wanted_profile_lut` and `profile_lut_path`
(`speedy-core/src/video_processor.rs:452-492`), and the audio warnings of the stitched (`:640-644`)
and stabilised (`:925-929`) routes. The shared claim: nothing the user asked for is dropped without
a warning.
-/

namespace Speedy.FixedWarnings

open Speedy.Color

/-- `profile_lut_path`: now every input except `standard` has one. -/
def lutPath : Input → Option (List Char)
  | .dlog => some c!"luts/mavic4_pro_dlog_to_rec709.cube"
  | .dlogM => some c!"luts/dji_dlogm_to_rec709.cube"
  | .slog => some c!"luts/sony_slog_to_rec709.cube"
  | .clog => some c!"luts/canon_clog_to_rec709.cube"
  | .vlog => some c!"luts/panasonic_vlog_to_rec709.cube"
  | .flog => some c!"luts/fujifilm_flog_to_rec709.cube"
  | .standard => none

/-- The LUT found, and whether "skipping color conversion" was logged. -/
structure Lookup where
  lut : Option Lut
  warned : Bool
  deriving DecidableEq

/-- `get_profile_lut`. `cacheOk` says whether a built-in LUT could be written to the cache. -/
def profileLookup (i : Input) (onDisk : Input → Bool) (cacheOk : Bool) : Lookup :=
  match lutPath i with
  | none => ⟨none, false⟩
  | some _ =>
    if onDisk i then ⟨some (.profile i), false⟩
    else if embedded i && cacheOk then ⟨some (.profile i), false⟩
    else ⟨none, true⟩

/-- `wanted_profile_lut` on the Rec.709 route, then `self.lut_file.or(profile_lut)`. -/
def fixedLookup (userLut : Bool) (i : Input) (onDisk : Input → Bool) (cacheOk : Bool) : Lookup :=
  if userLut then ⟨some .user, false⟩ else profileLookup i onDisk cacheOk

/-- State of the picture after the Rec.709 chain with `n` further adjustments. -/
def finalState (userLut : Bool) (i : Input) (onDisk : Input → Bool) (cacheOk : Bool) (n : Nat) :
    Option SdrState :=
  sdrRun (sdrStart i) (sdrChain (fixedLookup userLut i onDisk cacheOk).lut n)

/-- The four camera profiles without a built-in LUT. -/
def logProfiles : List Input := [.slog, .clog, .vlog, .flog]

/-- Each profile looks for its own file. -/
theorem lutPath_injective :
    ∀ i j : Input, lutPath i = lutPath j → i = j := by
  intro i j; cases i <;> cases j <;> decide

/-- **One contract for S-Log, C-Log, V-Log and F-Log.** Each has a LUT path. With the file present
it is applied, the result is Rec.709 and nothing is logged. Without it the picture is left alone and
the warning is logged. -/
theorem all_log_profiles_handled (i : Input) (hi : i ∈ logProfiles) (onDisk : Input → Bool)
    (cacheOk : Bool) (n : Nat) :
    (∃ p, lutPath i = some p) ∧
    (onDisk i = true → fixedLookup false i onDisk cacheOk = ⟨some (.profile i), false⟩ ∧
      finalState false i onDisk cacheOk n = some .rec709) ∧
    (onDisk i = false → fixedLookup false i onDisk cacheOk = ⟨none, true⟩ ∧
      finalState false i onDisk cacheOk n = some (.camera i)) := by
  simp only [logProfiles, List.mem_cons, List.not_mem_nil, or_false] at hi
  rcases hi with rfl | rfl | rfl | rfl <;>
    refine ⟨⟨_, rfl⟩, fun h => ?_, fun h => ?_⟩ <;>
    simp [finalState, fixedLookup, profileLookup, lutPath, embedded, h, sdrChain, sdrStart,
      sdrRun, sdrStep, sdrRun_grades]

/-- For every input, with or without `--lut`: the output is Rec.709 exactly when no warning was
logged. Footage is never left in camera log silently. -/
theorem fixed_unconverted_iff_warned (userLut : Bool) (i : Input) (onDisk : Input → Bool)
    (cacheOk : Bool) (n : Nat) :
    finalState userLut i onDisk cacheOk n = some .rec709 ↔
      (fixedLookup userLut i onDisk cacheOk).warned = false := by
  cases hd : onDisk i <;> cases userLut <;> cases i <;> cases cacheOk <;>
    simp [finalState, fixedLookup, profileLookup, lutPath, embedded, hd, sdrChain, sdrStart,
      sdrRun, sdrStep, sdrRun_grades]

/-- Still at most one LUT, and always one that fits the footage. -/
theorem fixed_chain_well_formed (userLut : Bool) (i : Input) (onDisk : Input → Bool)
    (cacheOk : Bool) (n : Nat) :
    finalState userLut i onDisk cacheOk n ≠ none ∧
      (sdrChain (fixedLookup userLut i onDisk cacheOk).lut n).countP isLut ≤ 1 := by
  constructor
  · cases hd : onDisk i <;> cases userLut <;> cases i <;> cases cacheOk <;>
      simp [finalState, fixedLookup, profileLookup, lutPath, embedded, hd, sdrChain, sdrStart,
        sdrRun, sdrStep, sdrRun_grades]
  · unfold sdrChain
    rw [List.countP_append, count_grades]
    cases (fixedLookup userLut i onDisk cacheOk).lut with
    | none => simp
    | some l => cases l <;> simp [isLut]

/-- What changed: only V-Log and F-Log, which the base commit dropped without looking. -/
theorem fixed_lookup_differs_only_for_vlog_flog (userLut : Bool) (i : Input)
    (onDisk : Input → Bool) (hv : i ≠ .vlog) (hf : i ≠ .flog) :
    (fixedLookup userLut i onDisk true).lut = chooseLut userLut i onDisk := by
  cases hd : onDisk i <;> cases userLut <;> cases i <;>
    simp_all [fixedLookup, profileLookup, lutPath, chooseLut, hasLutPath, embedded]

/-! ## Dropped audio (finding 11) -/

/-- Only a single unstabilised clip keeps its sound. -/
def keepsAudio (stabilize : Bool) (clips : List Bool) : Bool :=
  !stabilize && clips.length == 1

/-- `clips` holds each clip's `has_audio`. The stabilised route warns first and for any number of
clips; the plain route warns when stitching. -/
def audioWarned (stabilize : Bool) (clips : List Bool) : Bool :=
  if stabilize then clips.any id
  else if 1 < clips.length then clips.any id
  else false

/-- A warning is logged exactly when there was sound and the route drops it. -/
theorem fixed_dropped_audio_iff_warned (stabilize : Bool) (clips : List Bool) (h : clips ≠ []) :
    audioWarned stabilize clips = true ↔
      (keepsAudio stabilize clips = false ∧ ∃ a ∈ clips, a = true) := by
  have hl : 0 < clips.length := List.length_pos_iff.mpr h
  cases stabilize
  · by_cases h1 : 1 < clips.length
    · have : clips.length ≠ 1 := by omega
      simp [audioWarned, keepsAudio, h1, this]
    · have : clips.length = 1 := by omega
      simp [audioWarned, keepsAudio, this]
  · simp [audioWarned, keepsAudio]

end Speedy.FixedWarnings
