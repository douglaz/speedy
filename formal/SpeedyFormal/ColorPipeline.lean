/-!
# Colour pipeline selection and well-formedness

Models `InputColor`/`OutputColor`/`WorkingColor`, `VideoProcessor::validate`
(`speedy-core/src/video_processor.rs:271-350`), the LUT choice (`:468-486`, `:817-835`),
`resolve_output_color` (`speedy-cli/src/main.rs:413-425`) and `hdr_filters`
(`speedy-core/src/color.rs:292-374`).

Each filter is a typed step between image states. A chain is well formed when it runs from the
camera's state to the delivery state; a second conversion LUT, or a LUT in the wrong space, has no
type and makes the run fail.

This module describes the base commit `abf8884`, before the fixes; line numbers are from there. The new
LUT lookup is in `FixedWarnings.lean`; the HDR route is unchanged by the fixes.
-/

namespace Speedy.Color

inductive Input
  | standard | dlog | dlogM | slog | clog | vlog | flog
  deriving DecidableEq

inductive Output
  | rec709 | hlg
  deriving DecidableEq

inductive Working
  | cg | cct
  deriving DecidableEq

/-! ## Rec.709 route -/

/-- `profile_lut_path`: which inputs have a conversion LUT to look for at all. -/
def hasLutPath : Input → Bool
  | .dlog | .dlogM | .slog | .clog => true
  | .standard | .vlog | .flog => false

/-- `EMBEDDED_LUTS`: which of those are compiled into the binary. This file assumes that they can be
written to the cache; `FixedWarnings` also covers a cache that cannot be written. -/
def embedded : Input → Bool
  | .dlog | .dlogM => true
  | _ => false

inductive Lut
  | user
  | profile (i : Input)
  deriving DecidableEq

/-- `self.lut_file.clone().or(profile_lut)`; `onDisk i` says whether `luts/…` exists for `i`. -/
def chooseLut (userLut : Bool) (i : Input) (onDisk : Input → Bool) : Option Lut :=
  if userLut then some .user
  else if hasLutPath i && (onDisk i || embedded i) then some (.profile i) else none

/-- Colour steps of the Rec.709 chain. `grade` covers dehaze, eq, curves and the rest. -/
inductive SdrStep
  | lut (l : Lut)
  | grade
  deriving DecidableEq

inductive SdrState
  | camera (i : Input)
  | rec709
  deriving DecidableEq

/-- `standard` footage is Rec.709 already. -/
def sdrStart : Input → SdrState
  | .standard => .rec709
  | i => .camera i

/-- A profile LUT only accepts its own camera encoding. A user LUT is trusted on whatever it is
given, once: the user chose it for this footage. Its result is display-referred. -/
def sdrStep : SdrState → SdrStep → Option SdrState
  | .camera i, .lut (.profile j) => if i = j then some .rec709 else none
  | .rec709, .lut (.profile _) => none
  | _, .lut .user => some .rec709
  | s, .grade => some s

def sdrRun : SdrState → List SdrStep → Option SdrState
  | s, [] => some s
  | s, x :: xs => (sdrStep s x).bind (sdrRun · xs)

/-- `apply_grade_with_lut`: at most one LUT, then `grades` display-referred adjustments. -/
def sdrChain (l : Option Lut) (grades : Nat) : List SdrStep :=
  (match l with | some l => [.lut l] | none => []) ++ List.replicate grades .grade

def isLut : SdrStep → Bool
  | .lut _ => true
  | .grade => false

theorem sdrRun_grades (s : SdrState) (n : Nat) :
    sdrRun s (List.replicate n .grade) = some s := by
  induction n with
  | zero => rfl
  | succ n ih => cases s <;> exact ih

theorem count_grades (n : Nat) : (List.replicate n SdrStep.grade).countP isLut = 0 := by
  induction n with
  | zero => rfl
  | succ n ih => rw [List.replicate_succ, List.countP_cons, ih]; rfl

/-- The Rec.709 route never applies two LUTs: `--lut` replaces the profile LUT. -/
theorem sdr_no_double_lut (userLut : Bool) (i : Input) (onDisk : Input → Bool) (n : Nat) :
    (sdrChain (chooseLut userLut i onDisk) n).countP isLut ≤ 1 := by
  unfold sdrChain
  rw [List.countP_append, count_grades]
  cases chooseLut userLut i onDisk with
  | none => simp
  | some l => cases l <;> simp [isLut]

/-- The chosen LUT is always accepted by the footage it is applied to. -/
theorem sdr_chain_runs (userLut : Bool) (i : Input) (onDisk : Input → Bool) (n : Nat) :
    sdrRun (sdrStart i) (sdrChain (chooseLut userLut i onDisk) n) ≠ none := by
  unfold sdrChain chooseLut
  cases userLut <;> cases i <;> cases hd : onDisk _ <;>
    simp [hasLutPath, embedded, sdrStart, sdrRun, sdrStep, sdrRun_grades]

/-- Exactly when the output labelled Rec.709 really is Rec.709: the footage already was, or some
LUT was found. -/
theorem sdr_reaches_rec709_iff (userLut : Bool) (i : Input) (onDisk : Input → Bool) (n : Nat) :
    sdrRun (sdrStart i) (sdrChain (chooseLut userLut i onDisk) n) = some .rec709 ↔
      i = .standard ∨ userLut = true ∨ (hasLutPath i = true ∧ (onDisk i || embedded i) = true) := by
  unfold sdrChain chooseLut
  cases userLut <;> cases i <;> cases hd : onDisk _ <;>
    simp [hasLutPath, embedded, sdrStart, sdrRun, sdrStep, sdrRun_grades]

/-- The two DJI profiles always convert, whatever is on disk. -/
theorem dji_profiles_always_convert (i : Input) (hi : i = .dlog ∨ i = .dlogM)
    (onDisk : Input → Bool) (n : Nat) :
    sdrRun (sdrStart i) (sdrChain (chooseLut false i onDisk) n) = some .rec709 := by
  rw [sdr_reaches_rec709_iff]
  rcases hi with rfl | rfl <;> simp [hasLutPath, embedded]

/-- Discrepancy: V-Log and F-Log are accepted as inputs but, without `--lut`, are never converted.
The output is still camera log, whatever files are installed, and Rust logs no warning. -/
theorem vlog_flog_never_converted (i : Input) (hi : i = .vlog ∨ i = .flog)
    (onDisk : Input → Bool) (n : Nat) :
    sdrRun (sdrStart i) (sdrChain (chooseLut false i onDisk) n) = some (.camera i) := by
  rcases hi with rfl | rfl <;>
    simp [sdrChain, chooseLut, hasLutPath, sdrStart, sdrRun_grades]

/-! ## HDR route -/

inductive HdrState
  | cameraYuv | cameraRgb | scene (w : Working) | hlgRgb | hlgYuv
  deriving DecidableEq

inductive HdrStep
  | yuvToRgb               -- `input_stage`
  | idt (w : Working)      -- D-Log / D-Gamut to ACEScg or ACEScct
  | veil                   -- dehaze plus exposure, linear light
  | gain                   -- exposure alone, linear light
  | toCct (from_ : Working)
  | contrast
  | saturation
  | lut
  | odt (w : Working)      -- ACES 2.0 output transform
  | rgbToYuv               -- `output_stage`
  deriving DecidableEq

def hdrStep : HdrState → HdrStep → Option HdrState
  | .cameraYuv, .yuvToRgb => some .cameraRgb
  | .cameraRgb, .idt w => some (.scene w)
  | .scene .cg, .veil => some (.scene .cg)
  | .scene .cg, .gain => some (.scene .cg)
  | .scene w, .toCct v => if v = w ∧ w ≠ .cct then some (.scene .cct) else none
  | .scene .cct, .contrast => some (.scene .cct)
  | .scene .cct, .saturation => some (.scene .cct)
  | .scene .cct, .lut => some (.scene .cct)
  | .scene w, .odt v => if v = w then some .hlgRgb else none
  | .hlgRgb, .rgbToYuv => some .hlgYuv
  | _, _ => none

def hdrRun : HdrState → List HdrStep → Option HdrState
  | s, [] => some s
  | s, x :: xs => (hdrStep s x).bind (hdrRun · xs)

/-- The numeric grade (`HdrGrade`). -/
structure Grade where
  exposure : Rat
  contrast : Rat
  saturation : Rat
  dehaze : Rat
  lut : Bool

/-- `contrast * (1 + DEHAZE_CONTRAST * haze)` -/
def Grade.totalContrast (g : Grade) : Rat := g.contrast * (1 + 3 / 10 * g.dehaze)
/-- `1 + DEHAZE_SATURATION * haze` -/
def Grade.hazeSaturation (g : Grade) : Rat := 1 + 7 / 10 * g.dehaze

/-- `hdr_filters` as a function of the branch conditions it tests. -/
def hdrChainOf (haze expo con sat1 sat2 lut : Bool) (working : Working) : List HdrStep :=
  let linear := expo || haze
  let cct := con || (sat1 || sat2) || lut
  let space : Working := if linear then .cg else if cct then .cct else working
  [.yuvToRgb, .idt space]
    ++ (if haze then [.veil] else if expo then [.gain] else [])
    ++ (if cct then
          (if space ≠ .cct then [.toCct space] else [])
            ++ (if con then [.contrast] else [])
            ++ (if sat1 then [.saturation] else [])
            ++ (if sat2 then [.saturation] else [])
            ++ (if lut then [.lut] else [])
        else [])
    ++ [.odt (if cct then .cct else space), .rgbToYuv]

def hdrChain (g : Grade) (working : Working) : List HdrStep :=
  hdrChainOf (decide (0 < g.dehaze)) (decide (g.exposure ≠ 0)) (decide (g.totalContrast ≠ 1))
    (decide (g.saturation ≠ 1)) (decide (g.hazeSaturation ≠ 1)) g.lut working

/-- Every HDR chain speedy can build converts camera YUV to HLG YUV, with each operator in the
space it is defined in. -/
theorem hdr_chain_well_formed (g : Grade) (w : Working) :
    hdrRun .cameraYuv (hdrChain g w) = some .hlgYuv := by
  unfold hdrChain
  generalize decide (0 < g.dehaze) = a, decide (g.exposure ≠ 0) = b,
    decide (g.totalContrast ≠ 1) = c, decide (g.saturation ≠ 1) = d,
    decide (g.hazeSaturation ≠ 1) = e, g.lut = f
  cases w <;> cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> cases f <;> rfl

def isIdt : HdrStep → Bool | .idt _ => true | _ => false
def isOdt : HdrStep → Bool | .odt _ => true | _ => false

/-- One input transform, one output transform, and the user's LUT exactly once if there is one. -/
theorem hdr_no_double_transform (g : Grade) (w : Working) :
    (hdrChain g w).countP isIdt = 1 ∧ (hdrChain g w).countP isOdt = 1 ∧
      (hdrChain g w).countP (· == .lut) = g.lut.toNat := by
  unfold hdrChain
  generalize decide (0 < g.dehaze) = a, decide (g.exposure ≠ 0) = b,
    decide (g.totalContrast ≠ 1) = c, decide (g.saturation ≠ 1) = d,
    decide (g.hazeSaturation ≠ 1) = e, g.lut = f
  cases w <;> cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> cases f <;>
    exact ⟨rfl, rfl, rfl⟩

/-! ### Numeric parameters

`exposure=exposure=e:black=b` computes `(x - b) / (2^-e - b)`. The model carries `p = 2^-e`, which
is what the Rust code solves for before taking `log2`. -/

/-- FFmpeg's `exposure` filter. -/
def expo (p black x : Rat) : Rat := (x - black) / (p - black)

/-- `ACESCCT_MID_GREY` -/
def grey : Rat := 4135884 / 10000000

def contrastBlack (c : Rat) : Rat := grey * (1 - 1 / c)
def contrastP (c : Rat) : Rat := grey + (1 - grey) / c

/-- The two solved parameters give exactly the documented operator. -/
theorem contrast_is_pivoted_gain (c x : Rat) (hc : 0 < c) :
    expo (contrastP c) (contrastBlack c) x = (x - grey) * c + grey := by
  have e : contrastP c - contrastBlack c = 1 / c := by
    unfold contrastP contrastBlack; grind
  unfold expo
  rw [e]
  unfold contrastBlack; grind

/-- `1.0 / gain + veil` with `gain = 2^exposure * pivot / (pivot - veil)`; `s` is `2^exposure`. -/
def veilOf (haze : Rat) : Rat := 1 / 10 * haze
def dehazeGain (s haze : Rat) : Rat := s * (3 / 10) / (3 / 10 - veilOf haze)
def dehazeP (s haze : Rat) : Rat := 1 / dehazeGain s haze + veilOf haze

/-- Dehaze subtracts the veil and applies the gain. -/
theorem dehaze_is_veil_subtraction (s haze x : Rat) :
    expo (dehazeP s haze) (veilOf haze) x = dehazeGain s haze * (x - veilOf haze) := by
  have e : dehazeP s haze - veilOf haze = 1 / dehazeGain s haze := by
    unfold dehazeP; grind
  unfold expo
  rw [e, Rat.div_def, Rat.div_def, show (1 : Rat) * (dehazeGain s haze)⁻¹ = (dehazeGain s haze)⁻¹ by grind,
    Rat.inv_inv, Rat.mul_comm]

/-- The pivot moves only by the exposure the user asked for: dehaze does not dim the frame. -/
theorem dehaze_pivot_fixed (s haze : Rat) (h1 : haze ≤ 1) :
    expo (dehazeP s haze) (veilOf haze) (3 / 10) = s * (3 / 10) := by
  rw [dehaze_is_veil_subtraction]
  have : 0 < 3 / 10 - veilOf haze := by unfold veilOf; grind
  unfold dehazeGain; grind

theorem inv_bounds {c lo hi a b : Rat} (hc : 0 < c) (h1 : lo ≤ c) (h2 : c ≤ hi)
    (ha : 0 ≤ a) (hb : 0 ≤ b) (hah : a * hi ≤ 1) (hbl : 1 ≤ b * lo) :
    a ≤ 1 / c ∧ 1 / c ≤ b := by
  have hi' := Rat.inv_pos.mpr hc
  have e : c * c⁻¹ = 1 := Rat.mul_inv_cancel c (by grind)
  have e1 : 1 / c = c⁻¹ := by grind
  rw [e1]
  constructor
  · have x1 : a * c ≤ 1 := Rat.le_trans (Rat.mul_le_mul_of_nonneg_left h2 ha) hah
    have x2 := Rat.mul_le_mul_of_nonneg_right x1 (Rat.le_of_lt hi')
    rw [Rat.mul_assoc, e, Rat.mul_one, Rat.one_mul] at x2
    exact x2
  · have x1 : 1 ≤ b * c := Rat.le_trans hbl (Rat.mul_le_mul_of_nonneg_left h1 hb)
    have x2 := Rat.mul_le_mul_of_nonneg_right x1 (Rat.le_of_lt hi')
    rw [Rat.mul_assoc, e, Rat.mul_one, Rat.one_mul] at x2
    exact x2

/-- For every contrast `validate` admits (`0.3..=2`, times at most `1.3` from dehaze), the filter's
options stay inside FFmpeg's limits: `|black| ≤ 1` and `|exposure| ≤ 3` (`1/8 ≤ 2^-e ≤ 8`). -/
theorem contrast_options_in_range (c : Rat) (h1 : 3 / 10 ≤ c) (h2 : c ≤ 26 / 10) :
    -1 ≤ contrastBlack c ∧ contrastBlack c ≤ 1 ∧ 1 / 8 ≤ contrastP c ∧ contrastP c ≤ 8 := by
  obtain ⟨b1, b2⟩ := inv_bounds (a := 10 / 26) (b := 10 / 3) (by grind) h1 h2
    (by grind) (by grind) (by grind) (by grind)
  have e : (1 - grey) / c = (1 - grey) * (1 / c) := by grind
  unfold contrastBlack contrastP
  rw [e]
  unfold grey
  refine ⟨?_, ?_, ?_, ?_⟩ <;> grind

/-- The same for the dehaze stage at every strength in `[0, 1]` and exposure in `[-3, 3]` stops,
where the Rust test only samples the corners at strength 1. -/
theorem dehaze_options_in_range (s haze : Rat) (h0 : 0 ≤ haze) (h1 : haze ≤ 1)
    (s1 : 1 / 8 ≤ s) (s2 : s ≤ 8) :
    0 ≤ veilOf haze ∧ veilOf haze ≤ 1 ∧ 1 / 8 ≤ dehazeP s haze ∧ dehazeP s haze ≤ 8 := by
  have hs : 0 < s := by grind
  have hv : 0 < 3 / 10 - veilOf haze := by unfold veilOf; grind
  obtain ⟨b1, b2⟩ := inv_bounds (a := 1 / 8) (b := 8) hs s1 s2
    (by grind) (by grind) (by grind) (by grind)
  have e : 1 / dehazeGain s haze = (1 / s) * (1 - haze / 3) := by
    unfold dehazeGain
    have : 3 / 10 - veilOf haze = 3 / 10 * (1 - haze / 3) := by unfold veilOf; grind
    rw [this] at hv ⊢
    have hq : 1 - haze / 3 ≠ 0 := by grind
    grind
  have hq : 0 ≤ 1 - haze / 3 := by grind
  have m1 := Rat.mul_le_mul_of_nonneg_right b1 hq
  have m2 := Rat.mul_le_mul_of_nonneg_right b2 hq
  unfold dehazeP
  rw [e]
  unfold veilOf
  refine ⟨?_, ?_, ?_, ?_⟩ <;> grind

/-- `AP1_LUMA` -/
def lumaR : Rat := 27222872 / 100000000
def lumaG : Rat := 67408177 / 100000000
def lumaB : Rat := 5368952 / 100000000

/-- One `colorchannelmixer` row, `w * (1 - s)` per channel plus `s` on the diagonal, is
`luma + s * (channel - luma)`. Stated for the red output. -/
theorem mixer_row_is_saturation (s r g b : Rat) :
    (lumaR * (1 - s) + s) * r + lumaG * (1 - s) * g + lumaB * (1 - s) * b =
      (lumaR * r + lumaG * g + lumaB * b) + s * (r - (lumaR * r + lumaG * g + lumaB * b)) := by
  grind

/-- Every coefficient of both saturation stages (`--saturation` in `[0, 2]`, dehaze factor in
`[1, 1.7]`) is inside `colorchannelmixer`'s `[-2, 2]`. -/
theorem mixer_coeffs_in_range (s : Rat) (h0 : 0 ≤ s) (h2 : s ≤ 2) :
    ∀ w ∈ [lumaR, lumaG, lumaB],
      -2 ≤ w * (1 - s) ∧ w * (1 - s) ≤ 2 ∧ -2 ≤ w * (1 - s) + s ∧ w * (1 - s) + s ≤ 2 := by
  intro w hw
  simp only [List.mem_cons, List.not_mem_nil, or_false] at hw
  rcases hw with rfl | rfl | rfl <;> simp only [lumaR, lumaG, lumaB] <;>
    refine ⟨?_, ?_, ?_, ?_⟩ <;> grind

/-! ## Selection -/

/-- The options `validate` looks at. -/
structure Config where
  input : Input
  output : Output
  userLut : Bool
  lutSpace : Bool          -- `--lut-space acescct` given
  exposure : Option Rat
  preset : Bool
  stabilize : Bool
  rec709Only : Bool        -- any of curves, vibrance, hue shift, denoise, …
  x265 : Bool              -- effective codec is libx265
  contrast : Rat
  saturation : Rat
  dehaze : Option Rat
  working : Working

/-- `VideoProcessor::validate(..).is_ok()` -/
def Config.valid (c : Config) : Bool :=
  match c.output with
  | .rec709 => c.exposure.isNone && !c.lutSpace
  | .hlg =>
    decide (c.input = .dlog) && !c.preset && !c.stabilize
      && c.dehaze.all (fun h => decide (0 ≤ h) && decide (h ≤ 1))
      && !c.rec709Only && (!c.userLut || c.lutSpace) && c.x265
      && c.exposure.all (fun e => decide (-3 ≤ e) && decide (e ≤ 3))
      && decide (3 / 10 ≤ c.contrast) && decide (c.contrast ≤ 2)
      && decide (0 ≤ c.saturation) && decide (c.saturation ≤ 2)

/-- The colour chain a run uses. -/
inductive Route
  | sdr (chain : List SdrStep)
  | hdr (chain : List HdrStep)

/-- `plan`: refuse, or build one chain. `7/10` is `HLG_DEFAULT_EXPOSURE`. -/
def Config.plan (c : Config) (onDisk : Input → Bool) (grades : Nat) : Option Route :=
  if c.valid then
    match c.output with
    | .rec709 => some (.sdr (sdrChain (chooseLut c.userLut c.input onDisk) grades))
    | .hlg => some (.hdr (hdrChain
        ⟨c.exposure.getD (7 / 10), c.contrast, c.saturation, c.dehaze.getD 0, c.userLut⟩ c.working))
  else none

/-- The chain type-checks from this input and does not convert twice. -/
def Route.WellFormed (i : Input) : Route → Prop
  | .sdr ch => sdrRun (sdrStart i) ch ≠ none ∧ ch.countP isLut ≤ 1
  | .hdr ch => i = .dlog ∧ hdrRun .cameraYuv ch = some .hlgYuv ∧
      ch.countP isIdt = 1 ∧ ch.countP isOdt = 1 ∧ ch.countP (· == .lut) ≤ 1

/-- Every accepted configuration has exactly one route, and that route is well formed. -/
theorem color_pipeline_unique (c : Config) (onDisk : Input → Bool) (n : Nat)
    (h : c.valid = true) :
    ∃ r, c.plan onDisk n = some r ∧ r.WellFormed c.input ∧
      ∀ r', c.plan onDisk n = some r' → r' = r := by
  cases ho : c.output with
  | rec709 =>
    refine ⟨.sdr (sdrChain (chooseLut c.userLut c.input onDisk) n),
      by simp only [Config.plan, h, ho, ite_true],
      ⟨sdr_chain_runs _ _ _ _, sdr_no_double_lut _ _ _ _⟩, ?_⟩
    intro r' hr'
    simp only [Config.plan, h, ho, ite_true, Option.some.injEq] at hr'
    exact hr'.symm
  | hlg =>
    have hi : c.input = .dlog := by
      have h' := h
      unfold Config.valid at h'
      rw [ho] at h'
      simp only [Bool.and_eq_true, decide_eq_true_eq] at h'
      grind
    refine ⟨.hdr (hdrChain
        ⟨c.exposure.getD (7 / 10), c.contrast, c.saturation, c.dehaze.getD 0, c.userLut⟩ c.working),
      by simp only [Config.plan, h, ho, ite_true], ?_, ?_⟩
    · obtain ⟨a, b, e⟩ := hdr_no_double_transform
        ⟨c.exposure.getD (7 / 10), c.contrast, c.saturation, c.dehaze.getD 0, c.userLut⟩ c.working
      refine ⟨hi, hdr_chain_well_formed _ _, a, b, ?_⟩
      rw [e]; exact Bool.toNat_le _
    · intro r' hr'
      simp only [Config.plan, h, ho, ite_true, Option.some.injEq] at hr'
      exact hr'.symm

/-- An accepted HDR run keeps every numeric option inside the ranges proved above. -/
theorem valid_hdr_grade_bounds (c : Config) (h : c.valid = true) (ho : c.output = .hlg) :
    let haze := c.dehaze.getD 0
    0 ≤ haze ∧ haze ≤ 1 ∧ 3 / 10 ≤ c.contrast * (1 + 3 / 10 * haze) ∧
      c.contrast * (1 + 3 / 10 * haze) ≤ 26 / 10 ∧ 0 ≤ c.saturation ∧ c.saturation ≤ 2 := by
  intro haze
  unfold Config.valid at h
  rw [ho] at h
  simp only [Bool.and_eq_true, decide_eq_true_eq] at h
  obtain ⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨_, _⟩, _⟩, hd⟩, _⟩, _⟩, _⟩, _⟩, c1⟩, c2⟩, s1⟩, s2⟩ := h
  have hz : 0 ≤ haze ∧ haze ≤ 1 := by
    show 0 ≤ c.dehaze.getD 0 ∧ c.dehaze.getD 0 ≤ 1
    cases hh : c.dehaze with
    | none => simp only [Option.getD_none]; grind
    | some z => simpa [hh] using hd
  have k0 : 0 ≤ 3 / 10 * haze := by grind
  have k1 : 0 ≤ c.contrast * (3 / 10 * haze) := Rat.mul_nonneg (by grind) k0
  have k2 : c.contrast * (1 + 3 / 10 * haze) ≤ 2 * (1 + 3 / 10 * haze) :=
    Rat.mul_le_mul_of_nonneg_right c2 (by grind)
  refine ⟨hz.1, hz.2, ?_, ?_, s1, s2⟩ <;> grind

/-- `resolve_output_color` in the CLI. -/
def resolveOutput (i : Input) (preset : Bool) (requested : Option Output) : Output :=
  match requested with
  | some o => o
  | none => if i = .dlog ∧ preset = false then .hlg else .rec709

/-- Without `--output-color`, HDR is chosen exactly for D-Log without a preset, the only input for
which `validate` can accept it. -/
theorem default_hlg_iff (i : Input) (preset : Bool) :
    resolveOutput i preset none = .hlg ↔ i = .dlog ∧ preset = false := by
  cases i <;> cases preset <;> decide

end Speedy.Color
