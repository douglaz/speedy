import SpeedyFormal.Atempo

/-!
# Timeline: segments, stitching, retiming, resampling

speedy has one global speed per run and always uses whole clips, so its real timelines are the
segments `⟨0, duration, speed⟩` (`speedyClips`). The theorems are proved for arbitrary segments
`⟨start, stop, speed⟩`, which contains that case and would cover trims and per-segment ramps.

Rust anchors: `setpts=PTS/{m}` (`ffmpeg_wrapper.rs:217`), `setpts=PTS-STARTPTS` and `concat`
(`ffmpeg_wrapper.rs:512-521`), per-segment stabilised route (`video_processor.rs:1013-1040`),
`total_duration` (`video_processor.rs:605,648`), `target_dimensions` reduction
(`video_processor.rs:608-612`).

Line numbers are from the base commit `abf8884`. The fixes did not change this arithmetic.
-/

namespace Speedy.Timeline

open Speedy.Atempo

/-- A stretch `[start, stop)` of a source clip played at `speed`. -/
structure Seg where
  start : Rat
  stop : Rat
  speed : Rat

/-- Non-empty and played forwards. -/
def Seg.Valid (s : Seg) : Prop := s.start < s.stop ∧ 0 < s.speed

/-- Duration on the output timeline. -/
def Seg.out (s : Seg) : Rat := (s.stop - s.start) / s.speed

/-- `sum ((stop - start) / speed)`. -/
def total : List Seg → Rat
  | [] => 0
  | s :: ss => s.out + total ss

/-- A segment with its output interval `[lo, hi)`. -/
structure Placed where
  seg : Seg
  lo : Rat
  hi : Rat

/-- What the concat filter does: each segment starts where the previous one ended. -/
def place : Rat → List Seg → List Placed
  | _, [] => []
  | t, s :: ss => ⟨s, t, t + s.out⟩ :: place (t + s.out) ss

/-- Output time of source time `x`. -/
def Placed.pts (p : Placed) (x : Rat) : Rat := p.lo + (x - p.seg.start) / p.seg.speed

/-! ## Order lemmas for division -/

theorem div_lt_div {a b c : Rat} (hc : 0 < c) (h : a < b) : a / c < b / c := by
  rw [Rat.div_def, Rat.div_def]
  exact Rat.mul_lt_mul_of_pos_right h (Rat.inv_pos.mpr hc)

theorem div_nonneg {a c : Rat} (hc : 0 < c) (h : 0 ≤ a) : 0 ≤ a / c := by
  rw [Rat.div_def]
  exact Rat.mul_nonneg h (Rat.le_of_lt (Rat.inv_pos.mpr hc))

theorem div_le_div {a b c : Rat} (hc : 0 < c) (h : a ≤ b) : a / c ≤ b / c := by
  rw [Rat.div_def, Rat.div_def]
  exact Rat.mul_le_mul_of_nonneg_right h (Rat.le_of_lt (Rat.inv_pos.mpr hc))

/-! ## Placement -/

/-- No segment has zero or negative output duration. -/
theorem seg_out_pos (s : Seg) (h : s.Valid) : 0 < s.out := by
  have := div_lt_div h.2 (show (0 : Rat) < s.stop - s.start by have := h.1; grind)
  unfold Seg.out; grind

theorem total_nonneg (ss : List Seg) (h : ∀ s ∈ ss, s.Valid) : 0 ≤ total ss := by
  induction ss with
  | nil => exact Rat.le_refl
  | cons s ss ih =>
    have h1 := seg_out_pos s (h s List.mem_cons_self)
    have h2 := ih (fun x hx => h x (List.mem_cons_of_mem _ hx))
    simp only [total]; grind

theorem total_append (xs ys : List Seg) : total (xs ++ ys) = total xs + total ys := by
  induction xs with
  | nil => simp only [List.nil_append, total]; grind
  | cons x xs ih => simp only [List.cons_append, total, ih]; grind

/-- Appending clips never moves the ones already placed. -/
theorem place_append (t : Rat) (xs ys : List Seg) :
    place t (xs ++ ys) = place t xs ++ place (t + total xs) ys := by
  induction xs generalizing t with
  | nil => simp only [List.nil_append, place, total]; rw [show t + 0 = t by grind]
  | cons x xs ih =>
    simp only [List.cons_append, place, total, ih]
    rw [show t + x.out + total xs = t + (x.out + total xs) by grind]

/-- Every placed segment has positive length and lies inside the output. -/
theorem place_bounds (t : Rat) (ss : List Seg) (h : ∀ s ∈ ss, s.Valid) :
    ∀ p ∈ place t ss, t ≤ p.lo ∧ p.lo < p.hi ∧ p.hi ≤ t + total ss := by
  induction ss generalizing t with
  | nil => intro p hp; cases hp
  | cons s ss ih =>
    have h1 := seg_out_pos s (h s List.mem_cons_self)
    have hv := fun x hx => h x (List.mem_cons_of_mem _ hx)
    have h2 := total_nonneg ss hv
    intro p hp
    simp only [place, List.mem_cons] at hp
    simp only [total]
    rcases hp with rfl | hp
    · refine ⟨Rat.le_refl, ?_, ?_⟩ <;> grind
    · obtain ⟨a, b, c⟩ := ih (t + s.out) hv p hp
      refine ⟨?_, b, ?_⟩ <;> grind

/-- Output intervals never overlap, for any pair of segments. -/
theorem timeline_no_overlap (t : Rat) (ss : List Seg) (h : ∀ s ∈ ss, s.Valid) :
    (place t ss).Pairwise (fun p q => p.hi ≤ q.lo) := by
  induction ss generalizing t with
  | nil => exact List.Pairwise.nil
  | cons s ss ih =>
    have hv := fun x hx => h x (List.mem_cons_of_mem _ hx)
    exact List.Pairwise.cons (fun q hq => (place_bounds _ ss hv q hq).1) (ih _ hv)

/-- Consecutive segments meet exactly: there is no gap at any cut. -/
theorem timeline_gapless (t : Rat) (ss : List Seg) (i : Nat) (h : i + 1 < (place t ss).length) :
    ((place t ss)[i]).hi = ((place t ss)[i + 1]).lo := by
  induction ss generalizing t i with
  | nil => simp [place] at h
  | cons s ss ih =>
    cases i with
    | zero =>
      cases ss with
      | nil => simp [place] at h
      | cons s' ss => rfl
    | succ i =>
      simp only [place, List.length_cons] at h
      simp only [place, List.getElem_cons_succ]
      exact ih (t + s.out) i (by omega)

/-- End of the last placed segment, or `t` for an empty timeline. -/
def endOf (t : Rat) (ps : List Placed) : Rat := (ps.getLast?.map Placed.hi).getD t

/-- The output ends exactly `sum ((stop - start) / speed)` after it begins. -/
theorem timeline_duration_conservation (t : Rat) (ss : List Seg) :
    endOf t (place t ss) = t + total ss := by
  induction ss generalizing t with
  | nil => simp only [endOf, place, total, List.getLast?_nil, Option.map_none, Option.getD_none]
           grind
  | cons s ss ih =>
    have key := ih (t + s.out)
    simp only [endOf, place, total] at key ⊢
    rw [show t + (s.out + total ss) = t + s.out + total ss by grind, ← key]
    cases ss with
    | nil => rfl
    | cons s' ss => simp only [place, List.getLast?_cons_cons]; simp [List.getLast?_cons]

/-! ## Timestamps -/

/-- Retiming keeps frames in order. -/
theorem pts_strictMono (p : Placed) (h : 0 < p.seg.speed) {x y : Rat} (hxy : x < y) :
    p.pts x < p.pts y := by
  have := div_lt_div h (show x - p.seg.start < y - p.seg.start by grind)
  unfold Placed.pts; grind

/-- A clip's kept frames: valid segment, increasing timestamps, all inside the segment. -/
def FramesOk (c : Seg × List Rat) : Prop :=
  c.1.Valid ∧ c.2.Pairwise (· < ·) ∧ ∀ x ∈ c.2, c.1.start ≤ x ∧ x < c.1.stop

/-- All output timestamps, in emission order. -/
def stitch : Rat → List (Seg × List Rat) → List Rat
  | _, [] => []
  | t, c :: cs =>
    c.2.map (fun x => t + (x - c.1.start) / c.1.speed) ++ stitch (t + c.1.out) cs

theorem clip_pts_bounds (t : Rat) (c : Seg × List Rat) (h : FramesOk c) :
    ∀ y ∈ c.2.map (fun x => t + (x - c.1.start) / c.1.speed), t ≤ y ∧ y < t + c.1.out := by
  intro y hy
  obtain ⟨x, hx, rfl⟩ := List.mem_map.mp hy
  obtain ⟨h1, h2⟩ := h.2.2 x hx
  have a := div_nonneg h.1.2 (show 0 ≤ x - c.1.start by grind)
  have b := div_lt_div h.1.2 (show x - c.1.start < c.1.stop - c.1.start by grind)
  unfold Seg.out
  constructor <;> grind

theorem stitch_ge (t : Rat) (cs : List (Seg × List Rat)) (h : ∀ c ∈ cs, FramesOk c) :
    ∀ y ∈ stitch t cs, t ≤ y := by
  induction cs generalizing t with
  | nil => intro y hy; cases hy
  | cons c cs ih =>
    intro y hy
    have hc := h c List.mem_cons_self
    simp only [stitch, List.mem_append] at hy
    rcases hy with hy | hy
    · exact (clip_pts_bounds t c hc y hy).1
    · have a := ih _ (fun x hx => h x (List.mem_cons_of_mem _ hx)) y hy
      have b := seg_out_pos c.1 hc.1
      grind

/-- Across every clip and every cut, output timestamps strictly increase. -/
theorem output_pts_strictly_increasing (t : Rat) (cs : List (Seg × List Rat))
    (h : ∀ c ∈ cs, FramesOk c) : (stitch t cs).Pairwise (· < ·) := by
  induction cs generalizing t with
  | nil => exact List.Pairwise.nil
  | cons c cs ih =>
    have hc := h c List.mem_cons_self
    have ht := fun x hx => h x (List.mem_cons_of_mem _ hx)
    refine List.pairwise_append.mpr ⟨?_, ih _ ht, ?_⟩
    · refine List.pairwise_map.mpr (hc.2.1.imp ?_)
      intro a b hab
      have := div_lt_div hc.1.2 (show a - c.1.start < b - c.1.start by grind)
      grind
    · intro a ha b hb
      have h1 := (clip_pts_bounds t c hc a ha).2
      have h2 := stitch_ge _ cs ht b hb
      grind

/-! ## speedy's own timelines -/

/-- Whole clips of the given durations at one global speed. -/
def speedyClips (r : Rat) (ds : List Rat) : List Seg := ds.map (fun d => ⟨0, d, r⟩)

def sum : List Rat → Rat
  | [] => 0
  | x :: xs => x + sum xs

/-- The whole output lasts `(sum of clip durations) / speed`. -/
theorem speedy_total (r : Rat) (ds : List Rat) : total (speedyClips r ds) = sum ds / r := by
  induction ds with
  | nil => simp only [speedyClips, List.map_nil, total, sum]; grind
  | cons d ds ih =>
    simp only [speedyClips, List.map_cons, total, Seg.out, sum] at ih ⊢
    rw [ih]; grind

/-- speedy has two stitching routes. The plain one concatenates at speed 1 and retimes once; the
stabilised one retimes each clip and then concatenates. Before frame-rate rounding they give every
frame the same timestamp. -/
theorem stitch_then_speed_eq_speed_then_stitch (r t : Rat) (cs : List (Rat × List Rat)) :
    (stitch t (cs.map fun c => (⟨0, c.1, 1⟩, c.2))).map (· / r) =
      stitch (t / r) (cs.map fun c => (⟨0, c.1, r⟩, c.2)) := by
  induction cs generalizing t with
  | nil => rfl
  | cons c cs ih =>
    simp only [List.map_cons, stitch, List.map_append, List.map_map, ih, Seg.out]
    congr 1
    · apply List.map_congr_left
      intro x _
      simp only [Function.comp]; grind
    · congr 1; grind

/-- The stitch route passes `total_duration = sum of source durations` to the progress bar while
FFmpeg reports output time. At the end of the encode the ratio is `1 / speed`, not `1`. -/
theorem rust_progress_ratio_at_end (r : Rat) (ds : List Rat) (hd : sum ds ≠ 0) :
    total (speedyClips r ds) / sum ds = 1 / r := by
  rw [speedy_total]; grind

/-- So the bar can only finish at exactly 100% when the speed is unchanged. -/
theorem rust_progress_complete_iff (r : Rat) (ds : List Rat) (hr : 0 < r) (hd : sum ds ≠ 0) :
    total (speedyClips r ds) / sum ds = 1 ↔ r = 1 := by
  rw [rust_progress_ratio_at_end r ds hd]
  constructor <;> intro h <;> grind

/-! ## Audio against video -/

/-- Each `atempo=f` stage divides the audio duration by `f`. -/
def audioDur (fs : List Rat) (d : Rat) : Rat := fs.foldl (· / ·) d

theorem audioDur_eq (fs : List Rat) (d : Rat) : audioDur fs d = d / prod fs := by
  induction fs generalizing d with
  | nil => simp only [audioDur, List.foldl_nil, prod]; grind
  | cons f fs ih =>
    have := ih (d / f)
    simp only [audioDur, List.foldl_cons, prod] at this ⊢
    rw [this, Rat.div_def, Rat.div_def, Rat.div_def, Rat.inv_mul_rev]; grind

/-- The audio that comes out of speedy's `atempo` chain lasts exactly as long as the video that
comes out of `setpts=PTS/speed`. -/
theorem audio_video_duration_parity (n : Nat) (r : Rat) (fs : List Rat)
    (h : audioChain n r = some fs) (d : Rat) :
    audioDur fs d = Seg.out ⟨0, d, r⟩ := by
  rw [audioDur_eq, atempo_prod_eq n r fs h]
  simp only [Seg.out]; grind

/-- The same over a whole stitch. speedy drops audio when stitching, so this is what a future audio
path would have to preserve. -/
theorem stitched_audio_video_parity (n : Nat) (r : Rat) (fs : List Rat)
    (h : audioChain n r = some fs) (ds : List Rat) :
    sum (ds.map (audioDur fs)) = total (speedyClips r ds) := by
  induction ds with
  | nil => rfl
  | cons d ds ih =>
    simp only [List.map_cons, sum, speedyClips, total] at ih ⊢
    rw [ih, audio_video_duration_parity n r fs h]

/-- `setpts=PTS/r` scales a stream's start offset; `atempo` keeps the first timestamp. For audio
that starts `o` after the video, sound recorded `x` after the audio start is heard at `o + x / r`
but seen at `(o + x) / r`. The error is this constant. -/
theorem av_start_offset_drift (o x r : Rat) :
    (o + x / r) - (o + x) / r = o * (1 - 1 / r) := by grind

/-- It vanishes only when the streams start together or the speed is unchanged. -/
theorem av_in_sync_iff (o r : Rat) (hr : 0 < r) : o * (1 - 1 / r) = 0 ↔ o = 0 ∨ r = 1 := by
  rw [Rat.mul_eq_zero]
  constructor
  · rintro (h | h)
    · exact Or.inl h
    · right; grind
  · rintro (h | h)
    · exact Or.inl h
    · right; subst h; grind

/-! ## Resampling to a constant frame rate -/

/-- `n` is `x` rounded to an integer in any direction (floor, ceiling or nearest). -/
def RoundsTo (n : Nat) (x : Rat) : Prop := (n : Rat) - x ≤ 1 ∧ x - (n : Rat) ≤ 1

/-- Frame `k` of a constant-rate stream is at `k / f`: strictly increasing. -/
theorem cfr_pts_strictMono (f : Rat) (hf : 0 < f) {j k : Nat} (h : j < k) :
    (j : Rat) / f < (k : Rat) / f :=
  div_lt_div hf (Rat.natCast_lt_natCast.mpr h)

/-- The `fps` filter changes a stream's duration by at most one frame. -/
theorem resample_error (n : Nat) (d f : Rat) (hf : 0 < f) (h : RoundsTo n (d * f)) :
    (n : Rat) / f - d ≤ 1 / f ∧ d - (n : Rat) / f ≤ 1 / f := by
  have a := div_le_div hf h.1
  have b := div_le_div hf h.2
  have e : d * f / f = d := by grind
  have e1 : ((n : Rat) - d * f) / f = (n : Rat) / f - d := by grind
  have e2 : (d * f - (n : Rat)) / f = d - (n : Rat) / f := by grind
  rw [e1] at a; rw [e2] at b
  exact ⟨a, b⟩

/-- The stabilised route resamples each of the `N` clips separately, so its error can grow to `N`
frames; the plain route resamples once and stays within one. -/
theorem per_segment_resample_drift (f : Rat) (hf : 0 < f) (cs : List (Nat × Rat))
    (h : ∀ c ∈ cs, RoundsTo c.1 (c.2 * f)) :
    sum (cs.map fun c => (c.1 : Rat) / f) - sum (cs.map (·.2)) ≤ (cs.length : Rat) / f ∧
    sum (cs.map (·.2)) - sum (cs.map fun c => (c.1 : Rat) / f) ≤ (cs.length : Rat) / f := by
  induction cs with
  | nil =>
    have : ((0 : Nat) : Rat) = 0 := rfl
    simp only [List.map_nil, sum, List.length_nil, this]
    constructor <;> grind
  | cons c cs ih =>
    obtain ⟨i1, i2⟩ := ih (fun x hx => h x (List.mem_cons_of_mem _ hx))
    obtain ⟨r1, r2⟩ := resample_error c.1 c.2 f hf (h c List.mem_cons_self)
    have e : ((cs.length + 1 : Nat) : Rat) / f = (cs.length : Rat) / f + 1 / f := by
      rw [Rat.natCast_add]
      have : ((1 : Nat) : Rat) = 1 := rfl
      rw [this]; grind
    simp only [List.map_cons, sum, List.length_cons, e]
    constructor <;> grind

/-! ## Stitch canvas -/

/-- `reduce(|a, b| (min a.w b.w, min a.h b.h))` over the clips' display sizes. -/
def targetDims : Nat × Nat → List (Nat × Nat) → Nat × Nat
  | acc, [] => acc
  | acc, d :: ds => targetDims (min acc.1 d.1, min acc.2 d.2) ds

/-- The common canvas fits inside every clip, so nothing is ever upscaled. -/
theorem target_never_upscales (acc : Nat × Nat) (ds : List (Nat × Nat)) :
    ∀ d ∈ acc :: ds, (targetDims acc ds).1 ≤ d.1 ∧ (targetDims acc ds).2 ≤ d.2 := by
  induction ds generalizing acc with
  | nil => intro d hd; simp only [List.mem_singleton] at hd; subst hd; simp [targetDims]
  | cons e ds ih =>
    intro d hd
    have h0 := ih (min acc.1 e.1, min acc.2 e.2) _ List.mem_cons_self
    simp only [targetDims]
    simp only [List.mem_cons] at hd
    rcases hd with rfl | rfl | hd
    · simp only at h0; omega
    · simp only at h0; omega
    · exact ih _ d (List.mem_cons_of_mem _ hd)

end Speedy.Timeline
