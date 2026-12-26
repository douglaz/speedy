/-!
# `atempo` decomposition

Model of `FFmpegCommand::speed` (`speedy-core/src/ffmpeg_wrapper.rs:212-253`) and of
`validate_speed` (`speedy-core/src/video_processor.rs:1176-1181`).

The two Rust `while` loops have no iteration bound, so they are modelled with fuel:
`none` means "still running after `fuel` loop tests". Termination is then a theorem
(`atempo_terminates`), and so is non-termination for speeds `≤ 0` (`atempo_diverges_of_nonpos`).

Rationals stand in for `f64`. `f64_halve_exact`, `f64_double_exact` and `atempo_factors_f64` show
that every value the loops compute is itself a finite `f64`, so IEEE-754 rounding never fires and
the rational model computes the same numbers as the Rust code.

This module describes the base commit `abf8884`, before the fixes; line numbers are from there. The
guarded builder is in `FixedSpeed.lean`.
-/

namespace Speedy.Atempo

/-- Product of a filter chain's tempo factors: the overall tempo change. -/
def prod : List Rat → Rat
  | [] => 1
  | f :: fs => f * prod fs

theorem prod_append (xs ys : List Rat) : prod (xs ++ ys) = prod xs * prod ys := by
  induction xs with
  | nil => simp only [List.nil_append, prod]; grind
  | cons x xs ih => simp only [List.cons_append, prod, ih]; grind

/-! ## The Rust loops -/

/-- `while current > 2.0 { push("atempo=2.0"); current /= 2.0 }` -/
def fastLoop : Nat → Rat → Option (List Rat × Rat)
  | 0, _ => none
  | n + 1, c => if 2 < c then (fastLoop n (c / 2)).map (fun p => (2 :: p.1, p.2)) else some ([], c)

/-- `while current < 0.5 { push("atempo=0.5"); current *= 2.0 }` -/
def slowLoop : Nat → Rat → Option (List Rat × Rat)
  | 0, _ => none
  | n + 1, c =>
    if c < 1 / 2 then (slowLoop n (c * 2)).map (fun p => (1 / 2 :: p.1, p.2)) else some ([], c)

/-- The audio filters pushed by `FFmpegCommand::speed(m, true, _)`, statement by statement. -/
def audioChain (fuel : Nat) (m : Rat) : Option (List Rat) :=
  if m = 1 then some []
  else if 1 / 2 ≤ m ∧ m ≤ 2 then some [m]
  else
    (fastLoop fuel m).bind fun p =>
      (slowLoop fuel p.2).bind fun q =>
        some (p.1 ++ (if 1 < p.2 then [p.2] else []) ++ q.1 ++ (if q.2 < 1 then [q.2] else []))

/-! ## Loop specifications -/

theorem fastLoop_spec (n : Nat) (c : Rat) (a : List Rat) (c' : Rat)
    (h : fastLoop n c = some (a, c')) :
    (∀ f ∈ a, f = 2) ∧ prod a * c' = c ∧ c' ≤ 2 ∧ (a ≠ [] → 1 < c') ∧ (a = [] → c' = c) := by
  induction n generalizing c a c' with
  | zero => simp [fastLoop] at h
  | succ n ih =>
    unfold fastLoop at h
    split at h
    · rename_i hc
      cases hr : fastLoop n (c / 2) with
      | none => simp [hr] at h
      | some p =>
        obtain ⟨b, d⟩ := p
        simp only [hr, Option.map_some, Option.some.injEq, Prod.mk.injEq] at h
        obtain ⟨rfl, rfl⟩ := h
        obtain ⟨h1, h2, h3, h4, h5⟩ := ih _ _ _ hr
        refine ⟨?_, ?_, h3, ?_, ?_⟩
        · intro f hf
          rcases List.mem_cons.mp hf with rfl | hf
          · rfl
          · exact h1 f hf
        · simp only [prod]; grind
        · intro _
          by_cases hb : b = []
          · have := h5 hb; grind
          · exact h4 hb
        · intro hb; cases hb
    · rename_i hc
      simp only [Option.some.injEq, Prod.mk.injEq] at h
      obtain ⟨rfl, rfl⟩ := h
      refine ⟨by simp, by simp only [prod]; grind, by grind, by simp, by simp⟩

theorem slowLoop_spec (n : Nat) (c : Rat) (a : List Rat) (c' : Rat)
    (h : slowLoop n c = some (a, c')) :
    (∀ f ∈ a, f = 1 / 2) ∧ prod a * c' = c ∧ 1 / 2 ≤ c' ∧ (a ≠ [] → c' < 1) ∧
      (a = [] → c' = c) := by
  induction n generalizing c a c' with
  | zero => simp [slowLoop] at h
  | succ n ih =>
    unfold slowLoop at h
    split at h
    · rename_i hc
      cases hr : slowLoop n (c * 2) with
      | none => simp [hr] at h
      | some p =>
        obtain ⟨b, d⟩ := p
        simp only [hr, Option.map_some, Option.some.injEq, Prod.mk.injEq] at h
        obtain ⟨rfl, rfl⟩ := h
        obtain ⟨h1, h2, h3, h4, h5⟩ := ih _ _ _ hr
        refine ⟨?_, ?_, h3, ?_, ?_⟩
        · intro f hf
          rcases List.mem_cons.mp hf with rfl | hf
          · rfl
          · exact h1 f hf
        · simp only [prod]; grind
        · intro _
          by_cases hb : b = []
          · have := h5 hb; grind
          · exact h4 hb
        · intro hb; cases hb
    · rename_i hc
      simp only [Option.some.injEq, Prod.mk.injEq] at h
      obtain ⟨rfl, rfl⟩ := h
      refine ⟨by simp, by simp only [prod]; grind, by grind, by simp, by simp⟩

/-- Every shape the emitted chain can take. All headline theorems read off this. -/
theorem audioChain_cases (n : Nat) (r : Rat) (fs : List Rat) (h : audioChain n r = some fs) :
    (r = 1 ∧ fs = []) ∨
    (r ≠ 1 ∧ 1 / 2 ≤ r ∧ r ≤ 2 ∧ fs = [r]) ∨
    (2 < r ∧ ∃ a c, fs = a ++ [c] ∧ a ≠ [] ∧ (∀ f ∈ a, f = 2) ∧ 1 < c ∧ c ≤ 2 ∧
      prod a * c = r) ∨
    (r < 1 / 2 ∧ ∃ a c, fs = a ++ [c] ∧ a ≠ [] ∧ (∀ f ∈ a, f = 1 / 2) ∧ 1 / 2 ≤ c ∧ c < 1 ∧
      prod a * c = r) := by
  unfold audioChain at h
  split at h
  · rename_i h1; exact Or.inl ⟨h1, by simpa using h.symm⟩
  split at h
  · rename_i h1 h2; exact Or.inr (Or.inl ⟨h1, h2.1, h2.2, by simpa using h.symm⟩)
  rename_i h1 h2
  cases hf : fastLoop n r with
  | none => simp [hf] at h
  | some p =>
    obtain ⟨a, c⟩ := p
    simp only [hf, Option.bind_some] at h
    cases hs : slowLoop n c with
    | none => simp [hs] at h
    | some q =>
      obtain ⟨b, d⟩ := q
      simp only [hs, Option.bind_some, Option.some.injEq] at h
      obtain ⟨f1, f2, f3, f4, f5⟩ := fastLoop_spec _ _ _ _ hf
      obtain ⟨s1, s2, s3, s4, s5⟩ := slowLoop_spec _ _ _ _ hs
      by_cases hr : 2 < r
      · have ha : a ≠ [] := fun ha => by have := f5 ha; grind
        have hc : 1 < c := f4 ha
        have hb : b = [] := by
          cases n with
          | zero => simp [slowLoop] at hs
          | succ n =>
            have : ¬ c < 1 / 2 := by grind
            simp only [slowLoop, this, ite_false, Option.some.injEq, Prod.mk.injEq] at hs
            exact hs.1.symm
        have hd : d = c := s5 hb
        have hd' : ¬ d < 1 := by grind
        subst hb
        simp only [hc, ite_true, hd', ite_false, List.append_nil] at h
        exact Or.inr (Or.inr (Or.inl ⟨hr, a, c, h.symm, ha, f1, hc, f3, f2⟩))
      · have hr' : r < 1 / 2 := by grind
        have ha : a = [] := by
          cases n with
          | zero => simp [fastLoop] at hf
          | succ n =>
            simp only [fastLoop, hr, ite_false, Option.some.injEq, Prod.mk.injEq] at hf
            exact hf.1.symm
        have hc : c = r := f5 ha
        have hc' : ¬ 1 < c := by grind
        have hb : b ≠ [] := fun hb => by have := s5 hb; grind
        have hd : d < 1 := s4 hb
        subst ha
        simp only [hc', ite_false, hd, ite_true, List.nil_append] at h
        exact Or.inr (Or.inr (Or.inr ⟨hr', b, d, h.symm, hb, s1, s3, hd, by rw [s2, hc]⟩))

/-! ## Soundness -/

/-- Every emitted `atempo` factor is inside FFmpeg's narrowest accepted range `[0.5, 2.0]`
(newer FFmpeg accepts up to 100). -/
theorem atempo_factors_in_range (n : Nat) (r : Rat) (fs : List Rat)
    (h : audioChain n r = some fs) : ∀ f ∈ fs, 1 / 2 ≤ f ∧ f ≤ 2 := by
  intro f hf
  rcases audioChain_cases n r fs h with ⟨_, rfl⟩ | ⟨_, h1, h2, rfl⟩ |
      ⟨_, a, c, rfl, _, h2, h3, h4, _⟩ | ⟨_, a, c, rfl, _, h2, h3, h4, _⟩
  · cases hf
  · simp only [List.mem_singleton] at hf; subst hf; exact ⟨h1, h2⟩
  · simp only [List.mem_append, List.mem_singleton] at hf
    rcases hf with hf | rfl
    · rw [h2 f hf]; grind
    · grind
  · simp only [List.mem_append, List.mem_singleton] at hf
    rcases hf with hf | rfl
    · rw [h2 f hf]; grind
    · grind

/-- The emitted factors multiply to exactly the requested speed. -/
theorem atempo_prod_eq (n : Nat) (r : Rat) (fs : List Rat)
    (h : audioChain n r = some fs) : prod fs = r := by
  rcases audioChain_cases n r fs h with ⟨rfl, rfl⟩ | ⟨_, _, _, rfl⟩ |
      ⟨_, a, c, rfl, _, _, _, _, h5⟩ | ⟨_, a, c, rfl, _, _, _, _, h5⟩
  · rfl
  · simp only [prod]; grind
  · rw [prod_append]; simp only [prod]; grind
  · rw [prod_append]; simp only [prod]; grind

/-- Unit speed emits no filter at all. -/
theorem atempo_unit (n : Nat) : audioChain n 1 = some [] := by
  simp [audioChain]

/-- Conversely, only unit speed leaves the audio unfiltered. -/
theorem atempo_nil_iff (n : Nat) (r : Rat) (fs : List Rat) (h : audioChain n r = some fs) :
    fs = [] ↔ r = 1 := by
  constructor
  · intro hfs
    have := atempo_prod_eq n r fs h
    rw [hfs] at this
    exact this.symm
  · intro hr
    rw [hr, atempo_unit] at h
    exact (Option.some.inj h).symm

/-- A speed-up never emits a slowing (or no-op) stage and vice versa, so no stage undoes another. -/
theorem atempo_one_sided (n : Nat) (r : Rat) (fs : List Rat) (h : audioChain n r = some fs) :
    (1 < r → ∀ f ∈ fs, 1 < f) ∧ (r < 1 → ∀ f ∈ fs, f < 1) := by
  rcases audioChain_cases n r fs h with ⟨rfl, rfl⟩ | ⟨_, h1, h2, rfl⟩ |
      ⟨hr, a, c, rfl, _, h2, h3, h4, _⟩ | ⟨hr, a, c, rfl, _, h2, h3, h4, _⟩
  · simp
  · simp
  · refine ⟨fun _ f hf => ?_, fun hr' => absurd hr' (by grind)⟩
    simp only [List.mem_append, List.mem_singleton] at hf
    rcases hf with hf | rfl
    · rw [h2 f hf]; grind
    · exact h3
  · refine ⟨fun hr' => absurd hr' (by grind), fun _ f hf => ?_⟩
    simp only [List.mem_append, List.mem_singleton] at hf
    rcases hf with hf | rfl
    · rw [h2 f hf]; grind
    · exact h4

/-! ## Minimality -/

theorem pow_two_pos (n : Nat) : (0 : Rat) < 2 ^ n := Rat.pow_pos (by decide)

theorem pow_two_succ (n : Nat) : (2 : Rat) ^ (n + 1) = 2 * 2 ^ n := by
  rw [Rat.pow_succ, Rat.mul_comm]

theorem pow_two_mono {m n : Nat} (h : m ≤ n) : (2 : Rat) ^ m ≤ 2 ^ n := by
  induction n with
  | zero => have : m = 0 := by omega
            subst this; exact Rat.le_refl
  | succ n ih =>
    by_cases hm : m = n + 1
    · subst hm; exact Rat.le_refl
    · have h1 := ih (by omega)
      have h2 := pow_two_pos n
      rw [pow_two_succ]; grind

/-- A legal chain of `k` factors changes the tempo by at most `2 ^ k` in either direction. -/
theorem legal_chain_reach (fs : List Rat) (h : ∀ f ∈ fs, 1 / 2 ≤ f ∧ f ≤ 2) :
    0 < prod fs ∧ prod fs ≤ 2 ^ fs.length ∧ 1 ≤ prod fs * 2 ^ fs.length := by
  induction fs with
  | nil => simp only [prod, List.length_nil, Rat.pow_zero]; grind
  | cons f fs ih =>
    obtain ⟨h1, h2, h3⟩ := ih (fun g hg => h g (List.mem_cons_of_mem _ hg))
    obtain ⟨hf1, hf2⟩ := h f List.mem_cons_self
    have hp := pow_two_pos fs.length
    simp only [prod, List.length_cons, pow_two_succ]
    refine ⟨Rat.mul_pos (by grind) h1, ?_, ?_⟩
    · have a1 := Rat.mul_le_mul_of_nonneg_right hf2 (Rat.le_of_lt h1)
      grind
    · have a1 := Rat.mul_le_mul_of_nonneg_right hf1
        (Rat.le_of_lt (Rat.mul_pos h1 hp))
      grind

theorem prod_replicate_two (a : List Rat) (h : ∀ f ∈ a, f = 2) : prod a = 2 ^ a.length := by
  induction a with
  | nil => simp only [prod, List.length_nil, Rat.pow_zero]
  | cons x xs ih =>
    rw [prod, ih (fun f hf => h f (List.mem_cons_of_mem _ hf)), h x List.mem_cons_self,
      List.length_cons, pow_two_succ]

theorem prod_replicate_half (a : List Rat) (h : ∀ f ∈ a, f = 1 / 2) :
    prod a * 2 ^ a.length = 1 := by
  induction a with
  | nil => simp only [prod, List.length_nil, Rat.pow_zero]; grind
  | cons x xs ih =>
    have := ih (fun f hf => h f (List.mem_cons_of_mem _ hf))
    rw [prod, h x List.mem_cons_self, List.length_cons, pow_two_succ]; grind

/-- No legal `atempo` chain for the same speed is shorter than the one speedy emits. -/
theorem atempo_minimal (n : Nat) (r : Rat) (fs : List Rat) (h : audioChain n r = some fs)
    (gs : List Rat) (hg : ∀ f ∈ gs, 1 / 2 ≤ f ∧ f ≤ 2) (hp : prod gs = r) :
    fs.length ≤ gs.length := by
  obtain ⟨g1, g2, g3⟩ := legal_chain_reach gs hg
  rw [hp] at g1 g2 g3
  rcases audioChain_cases n r fs h with ⟨rfl, rfl⟩ | ⟨h1, _, _, rfl⟩ |
      ⟨_, a, c, rfl, _, h2, h3, _, h5⟩ | ⟨_, a, c, rfl, _, h2, _, h4, h5⟩
  · simp
  · cases gs with
    | nil => exact absurd hp.symm h1
    | cons => simp
  · rw [prod_replicate_two a h2] at h5
    have hlt : ¬ gs.length ≤ a.length := fun hle => by
      have m := pow_two_mono hle
      have k := Rat.mul_lt_mul_of_pos_left h3 (pow_two_pos a.length)
      grind
    simp only [List.length_append, List.length_cons, List.length_nil]; omega
  · have hh := prod_replicate_half a h2
    have hlt : ¬ gs.length ≤ a.length := fun hle => by
      have m := pow_two_mono hle
      have k := Rat.mul_le_mul_of_nonneg_left m (Rat.le_of_lt g1)
      have e : r * 2 ^ a.length = c := by rw [← h5]; grind
      grind
    simp only [List.length_append, List.length_cons, List.length_nil]; omega

/-! ## Termination and divergence -/

theorem fastLoop_terminates (n : Nat) (c : Rat) (h : c ≤ 2 ^ (n + 1)) :
    ∃ p, fastLoop (n + 1) c = some p ∧ p.1.length ≤ n := by
  induction n generalizing c with
  | zero =>
    have : ¬ 2 < c := by rw [pow_two_succ, Rat.pow_zero] at h; grind
    exact ⟨([], c), by simp [fastLoop, this], by simp⟩
  | succ n ih =>
    by_cases hc : 2 < c
    · rw [pow_two_succ] at h
      obtain ⟨p, hp, hl⟩ := ih (c / 2) (by grind)
      refine ⟨(2 :: p.1, p.2), ?_, by simp; omega⟩
      rw [fastLoop, ite_eq_left hc, hp]; rfl
    · exact ⟨([], c), by simp [fastLoop, hc], by simp⟩

theorem slowLoop_terminates (n : Nat) (c : Rat) (h : 1 ≤ c * 2 ^ (n + 1)) :
    ∃ p, slowLoop (n + 1) c = some p ∧ p.1.length ≤ n := by
  induction n generalizing c with
  | zero =>
    have : ¬ c < 1 / 2 := by rw [pow_two_succ, Rat.pow_zero] at h; grind
    exact ⟨([], c), by simp only [slowLoop, this, ite_false], by simp⟩
  | succ n ih =>
    by_cases hc : c < 1 / 2
    · rw [pow_two_succ] at h
      obtain ⟨p, hp, hl⟩ := ih (c * 2) (by grind)
      refine ⟨(1 / 2 :: p.1, p.2), ?_, by simp; omega⟩
      rw [slowLoop, ite_eq_left hc, hp]; rfl
    · exact ⟨([], c), by simp only [slowLoop, hc, ite_false], by simp⟩

/-- Speeds in `[2^-(k+1), 2^(k+1)]` finish within `k + 1` tests per loop and emit at most `k + 1`
filters. For a finite positive `f64`, `k = 1073` suffices. -/
theorem atempo_terminates_within (k : Nat) (r : Rat) (hhi : r ≤ 2 ^ (k + 1))
    (hlo : 1 ≤ r * 2 ^ (k + 1)) :
    ∃ fs, audioChain (k + 1) r = some fs ∧ fs.length ≤ k + 1 := by
  have key : ∃ fs, audioChain (k + 1) r = some fs := by
    unfold audioChain
    split
    · exact ⟨_, rfl⟩
    split
    · exact ⟨_, rfl⟩
    obtain ⟨p, hp, _⟩ := fastLoop_terminates k r hhi
    obtain ⟨_, _, _, p4, p5⟩ := fastLoop_spec _ _ p.1 p.2 hp
    have hlo' : 1 ≤ p.2 * 2 ^ (k + 1) := by
      by_cases hn : p.1 = []
      · rw [p5 hn]; exact hlo
      · have m : (2 : Rat) ^ 0 ≤ 2 ^ (k + 1) := pow_two_mono (Nat.zero_le _)
        rw [Rat.pow_zero] at m
        have := Rat.mul_le_mul_of_nonneg_right (Rat.le_of_lt (p4 hn))
          (Rat.le_of_lt (pow_two_pos (k + 1)))
        grind
    obtain ⟨q, hq, _⟩ := slowLoop_terminates k p.2 hlo'
    exact ⟨_, by simp only [hp, Option.bind_some, hq]; rfl⟩
  obtain ⟨fs, hfs⟩ := key
  refine ⟨fs, hfs, ?_⟩
  -- Minimality bounds the length: compare against the reach of a `k + 1`-factor chain.
  rcases audioChain_cases _ r fs hfs with ⟨_, rfl⟩ | ⟨_, _, _, rfl⟩ |
      ⟨_, a, c, rfl, _, h2, h3, _, h5⟩ | ⟨_, a, c, rfl, _, h2, _, h4, h5⟩
  · simp
  · simp
  · rw [prod_replicate_two a h2] at h5
    have hlt : ¬ k + 1 ≤ a.length := fun hle => by
      have m := pow_two_mono hle
      have t := Rat.mul_lt_mul_of_pos_left h3 (pow_two_pos a.length)
      grind
    simp only [List.length_append, List.length_cons, List.length_nil]; omega
  · have hh := prod_replicate_half a h2
    have hr : 0 < r := by
      have hq := pow_two_pos (k + 1)
      have : 0 < r * 2 ^ (k + 1) := by grind
      exact (Rat.mul_pos_iff_of_pos_right hq).mp this
    have hlt : ¬ k + 1 ≤ a.length := fun hle => by
      have m := pow_two_mono hle
      have t := Rat.mul_le_mul_of_nonneg_left m (Rat.le_of_lt hr)
      have e : r * 2 ^ a.length = c := by rw [← h5]; grind
      grind
    simp only [List.length_append, List.length_cons, List.length_nil]; omega

theorem natCast_le_pow_two (n : Nat) : (n : Rat) ≤ 2 ^ n := by
  induction n with
  | zero => rw [Rat.pow_zero]; decide
  | succ n ih =>
    have h1 : (2 : Rat) ^ 0 ≤ 2 ^ n := pow_two_mono (Nat.zero_le n)
    rw [Rat.pow_zero] at h1
    rw [pow_two_succ, Rat.natCast_add]
    have : ((1 : Nat) : Rat) = 1 := rfl
    grind

theorem exists_pow_two_ge (r : Rat) : ∃ k : Nat, r ≤ 2 ^ k := by
  refine ⟨r.ceil.toNat, ?_⟩
  have h1 : r ≤ (r.ceil : Rat) := Rat.le_ceil
  have h2 : (r.ceil : Rat) ≤ ((r.ceil.toNat : Int) : Rat) :=
    Rat.intCast_le_intCast.mpr (Int.self_le_toNat _)
  have h3 := natCast_le_pow_two r.ceil.toNat
  exact Rat.le_trans h1 (Rat.le_trans h2 h3)

/-- Both `while` loops terminate for every positive speed. -/
theorem atempo_terminates (r : Rat) (hr : 0 < r) : ∃ n fs, audioChain n r = some fs := by
  obtain ⟨a, ha⟩ := exists_pow_two_ge r
  obtain ⟨b, hb⟩ := exists_pow_two_ge (1 / r)
  have m1 : (2 : Rat) ^ a ≤ 2 ^ (a + b + 1) := pow_two_mono (by omega)
  have m2 : (2 : Rat) ^ b ≤ 2 ^ (a + b + 1) := pow_two_mono (by omega)
  have hb' : 1 / r ≤ 2 ^ (a + b + 1) := Rat.le_trans hb m2
  have h1 := Rat.mul_le_mul_of_nonneg_left hb' (Rat.le_of_lt hr)
  have h2 : r * (1 / r) = 1 := by grind
  obtain ⟨fs, hfs, _⟩ := atempo_terminates_within (a + b) r (Rat.le_trans ha m1) (by grind)
  exact ⟨_, fs, hfs⟩

theorem fastLoop_mono (n : Nat) (c : Rat) (p) (h : fastLoop n c = some p) :
    fastLoop (n + 1) c = some p := by
  induction n generalizing c p with
  | zero => simp [fastLoop] at h
  | succ n ih =>
    rw [fastLoop] at h ⊢
    split at h
    · rename_i hc
      rw [ite_eq_left hc]
      cases hr : fastLoop n (c / 2) with
      | none => simp [hr] at h
      | some q => rw [ih _ _ hr]; rw [hr] at h; exact h
    · rename_i hc; rw [ite_eq_right hc]; exact h

theorem slowLoop_mono (n : Nat) (c : Rat) (p) (h : slowLoop n c = some p) :
    slowLoop (n + 1) c = some p := by
  induction n generalizing c p with
  | zero => simp [slowLoop] at h
  | succ n ih =>
    rw [slowLoop] at h ⊢
    split at h
    · rename_i hc
      rw [ite_eq_left hc]
      cases hr : slowLoop n (c * 2) with
      | none => simp [hr] at h
      | some q => rw [ih _ _ hr]; rw [hr] at h; exact h
    · rename_i hc; rw [ite_eq_right hc]; exact h

theorem audioChain_mono (n k : Nat) (r : Rat) (fs) (h : audioChain n r = some fs) :
    audioChain (n + k) r = some fs := by
  induction k with
  | zero => exact h
  | succ k ih =>
    rw [← Nat.add_assoc]
    unfold audioChain at ih ⊢
    split at ih
    · rename_i h1; rw [ite_eq_left h1]; exact ih
    rename_i h1
    rw [ite_eq_right h1]
    split at ih
    · rename_i h2; rw [ite_eq_left h2]; exact ih
    rename_i h2
    rw [ite_eq_right h2]
    cases hf : fastLoop (n + k) r with
    | none => simp [hf] at ih
    | some p =>
      rw [fastLoop_mono _ _ _ hf]
      rw [hf] at ih
      simp only [Option.bind_some] at ih ⊢
      cases hs : slowLoop (n + k) p.2 with
      | none => simp [hs] at ih
      | some q => rw [slowLoop_mono _ _ _ hs]; rw [hs] at ih; exact ih

/-- The result does not depend on the fuel: the model has one answer per speed. -/
theorem atempo_deterministic (m n : Nat) (r : Rat) (fs gs : List Rat)
    (h1 : audioChain m r = some fs) (h2 : audioChain n r = some gs) : fs = gs := by
  have a := audioChain_mono m n r fs h1
  have b := audioChain_mono n m r gs h2
  rw [Nat.add_comm n m, a] at b
  exact Option.some.inj b

theorem slowLoop_diverges (n : Nat) (c : Rat) (h : c ≤ 0) : slowLoop n c = none := by
  induction n generalizing c with
  | zero => rfl
  | succ n ih =>
    have hc : c < 1 / 2 := by grind
    rw [slowLoop, ite_eq_left hc, ih (c * 2) (by grind)]; rfl

/-- For a zero or negative speed the Rust loop never exits, pushing one `String` per iteration.
`FFmpegCommand::speed` is public and does not check; only `VideoProcessor` calls
`validate_speed` first. -/
theorem atempo_diverges_of_nonpos (n : Nat) (r : Rat) (h : r ≤ 0) : audioChain n r = none := by
  have h1 : r ≠ 1 := by grind
  have h2 : ¬ (1 / 2 ≤ r ∧ r ≤ 2) := by grind
  have h3 : ¬ 2 < r := by grind
  unfold audioChain
  rw [ite_eq_right h1, ite_eq_right h2]
  cases n with
  | zero => rfl
  | succ n =>
    rw [fastLoop, ite_eq_right h3]
    simp only [Option.bind_some, slowLoop_diverges (n + 1) r h, Option.bind_none]

/-- Headline: for every positive speed there is exactly one emitted chain, it is legal for FFmpeg,
and it multiplies to the requested speed. -/
theorem atempo_sound (r : Rat) (hr : 0 < r) :
    ∃ fs, (∃ n, audioChain n r = some fs) ∧ (∀ f ∈ fs, 1 / 2 ≤ f ∧ f ≤ 2) ∧ prod fs = r ∧
      (∀ gs, (∃ n, audioChain n r = some gs) → gs = fs) := by
  obtain ⟨n, fs, h⟩ := atempo_terminates r hr
  exact ⟨fs, ⟨n, h⟩, atempo_factors_in_range n r fs h, atempo_prod_eq n r fs h,
    fun gs ⟨m, hm⟩ => atempo_deterministic m n r gs fs hm h⟩

/-! ## `validate_speed` -/

/-- The values an `f64` argument can take; `fin` covers every finite one. -/
inductive F64 where
  | nan
  | posInf
  | negInf
  | fin (q : Rat)

/-- `multiplier != 1.0 && (!multiplier.is_finite() || multiplier <= 0.0)` is an error. -/
def validateSpeed : F64 → Bool
  | .nan | .posInf | .negInf => false
  | .fin q => decide (q = 1) || decide (0 < q)

theorem validateSpeed_iff (v : F64) : validateSpeed v = true ↔ ∃ q, v = .fin q ∧ 0 < q := by
  cases v with
  | fin q =>
    simp only [validateSpeed, Bool.or_eq_true, decide_eq_true_eq, F64.fin.injEq,
      exists_eq_left']
    grind
  | _ => simp [validateSpeed]

/-- Whatever `VideoProcessor` lets through makes the chaining loop finish. -/
theorem validated_speed_terminates (v : F64) (h : validateSpeed v = true) :
    ∃ q n fs, v = .fin q ∧ audioChain n q = some fs ∧ prod fs = q := by
  obtain ⟨q, rfl, hq⟩ := (validateSpeed_iff v).mp h
  obtain ⟨n, fs, hfs⟩ := atempo_terminates q hq
  exact ⟨q, n, fs, rfl, hfs, atempo_prod_eq n q fs hfs⟩

/-! ## The loops are exact in binary floating point -/

/-- `q` is a finite binary float with `p` significand bits, least exponent `-E` and greatest
exponent `K - E`. -/
def IsBin (p E K : Nat) (q : Rat) : Prop :=
  ∃ (m : Int) (k : Nat), k ≤ K ∧ (m : Rat) < 2 ^ p ∧ -(2 ^ p) < (m : Rat) ∧
    q * 2 ^ E = m * 2 ^ k

/-- IEEE-754 binary64: 53 bits, least exponent -1074, greatest 971. -/
def IsF64 (q : Rat) : Prop := IsBin 53 1074 2045 q

theorem halve_exact {p E K : Nat} (hp : p ≤ E) {q : Rat} (hq : 2 < q) (h : IsBin p E K q) :
    IsBin p E K (q / 2) := by
  obtain ⟨m, k, hk, h1, h2, h3⟩ := h
  cases k with
  | zero =>
    exfalso
    rw [Rat.pow_zero] at h3
    have a := pow_two_mono hp
    have b := Rat.mul_lt_mul_of_pos_right hq (pow_two_pos E)
    have c := pow_two_pos E
    grind
  | succ k =>
    refine ⟨m, k, by omega, h1, h2, ?_⟩
    rw [pow_two_succ] at h3
    grind

theorem double_exact {p E K : Nat} (hE : E ≤ K) {q : Rat} (h0 : 0 < q) (hq : q < 1 / 2)
    (h : IsBin p E K q) : IsBin p E K (q * 2) := by
  obtain ⟨m, k, hk, h1, h2, h3⟩ := h
  by_cases hkK : k = K
  · exfalso
    subst hkK
    have hpos : 0 < (m : Rat) * 2 ^ k := by
      rw [← h3]; exact Rat.mul_pos h0 (pow_two_pos E)
    have hm : (0 : Rat) < m := (Rat.mul_pos_iff_of_pos_right (pow_two_pos k)).mp hpos
    have hm' : (0 : Int) < m := Rat.intCast_lt_intCast.mp hm
    have hm1 : ((1 : Int) : Rat) ≤ m := Rat.intCast_le_intCast.mpr (by omega)
    have hm1' : (1 : Rat) ≤ m := hm1
    have a := Rat.mul_le_mul_of_nonneg_right hm1' (Rat.le_of_lt (pow_two_pos k))
    have b := pow_two_mono hE
    have c := Rat.mul_lt_mul_of_pos_right hq (pow_two_pos E)
    have d := pow_two_pos E
    grind
  · refine ⟨m, k + 1, by omega, h1, h2, ?_⟩
    rw [pow_two_succ]
    grind

/-- `current /= 2.0` inside the first loop is exact on `f64`. -/
theorem f64_halve_exact {q : Rat} (hq : 2 < q) (h : IsF64 q) : IsF64 (q / 2) :=
  halve_exact (by omega) hq h

/-- `current *= 2.0` inside the second loop is exact on `f64`. -/
theorem f64_double_exact {q : Rat} (h0 : 0 < q) (hq : q < 1 / 2) (h : IsF64 q) :
    IsF64 (q * 2) :=
  double_exact (by omega) h0 hq h

theorem fastLoop_f64 (n : Nat) (c : Rat) (a : List Rat) (c' : Rat) (hc : IsF64 c)
    (h : fastLoop n c = some (a, c')) : IsF64 c' := by
  induction n generalizing c a c' with
  | zero => simp [fastLoop] at h
  | succ n ih =>
    rw [fastLoop] at h
    split at h
    · rename_i h2
      cases hr : fastLoop n (c / 2) with
      | none => simp [hr] at h
      | some p =>
        simp only [hr, Option.map_some, Option.some.injEq, Prod.mk.injEq] at h
        rw [← h.2]
        exact ih _ p.1 p.2 (f64_halve_exact h2 hc) hr
    · simp only [Option.some.injEq, Prod.mk.injEq] at h
      rw [← h.2]; exact hc

theorem slowLoop_f64 (n : Nat) (c : Rat) (a : List Rat) (c' : Rat) (h0 : 0 < c) (hc : IsF64 c)
    (h : slowLoop n c = some (a, c')) : IsF64 c' := by
  induction n generalizing c a c' with
  | zero => simp [slowLoop] at h
  | succ n ih =>
    rw [slowLoop] at h
    split at h
    · rename_i h2
      cases hr : slowLoop n (c * 2) with
      | none => simp [hr] at h
      | some p =>
        simp only [hr, Option.map_some, Option.some.injEq, Prod.mk.injEq] at h
        rw [← h.2]
        exact ih _ p.1 p.2 (by grind) (f64_double_exact h0 h2 hc) hr
    · simp only [Option.some.injEq, Prod.mk.injEq] at h
      rw [← h.2]; exact hc

/-- For an `f64` speed, the residual tempo left by each loop is an exact `f64`. With
`atempo_prod_eq` this makes the emitted chain exact, not merely accurate to rounding. -/
theorem atempo_factors_f64 (n : Nat) (r : Rat) (a b : List Rat) (c d : Rat) (hr : 0 < r)
    (h64 : IsF64 r) (hf : fastLoop n r = some (a, c)) (hs : slowLoop n c = some (b, d)) :
    IsF64 c ∧ IsF64 d := by
  have hc := fastLoop_f64 n r a c h64 hf
  obtain ⟨_, _, _, h4, h5⟩ := fastLoop_spec n r a c hf
  have h0 : 0 < c := by
    by_cases ha : a = []
    · rw [h5 ha]; exact hr
    · have := h4 ha; grind
  exact ⟨hc, slowLoop_f64 n c b d h0 hc hs⟩

/-! ## Boundary values, evaluated through the model -/

/-- `--speed 2` and `--speed 0.5` are single filters: the range test is inclusive. -/
theorem atempo_at_bounds (n : Nat) :
    audioChain n 2 = some [2] ∧ audioChain n (1 / 2) = some [1 / 2] := by
  constructor
  · unfold audioChain; rw [ite_eq_right (by grind), ite_eq_left (by grind)]
  · unfold audioChain; rw [ite_eq_right (by grind), ite_eq_left (by grind)]

/-- `--speed 10` emits `2, 2, 2, 1.25`, the vector pinned by the Rust test at
`speedy-cli/src/main.rs:765`. -/
theorem atempo_ten : audioChain 4 10 = some [2, 2, 2, 5 / 4] := by
  have e1 : (10 : Rat) / 2 / 2 / 2 = 5 / 4 := by grind
  have hf : fastLoop 4 10 = some ([2, 2, 2], 5 / 4) := by
    simp only [fastLoop, e1]
    rw [ite_eq_left (by grind), ite_eq_left (by grind), ite_eq_left (by grind), ite_eq_right (by grind)]
    rfl
  have hs : slowLoop 4 (5 / 4) = some ([], 5 / 4) := by
    rw [slowLoop, ite_eq_right (by grind)]
  unfold audioChain
  rw [ite_eq_right (by grind), ite_eq_right (by grind), hf]
  simp only [Option.bind_some, hs]
  rw [ite_eq_left (by grind), ite_eq_right (by grind)]
  rfl

end Speedy.Atempo
