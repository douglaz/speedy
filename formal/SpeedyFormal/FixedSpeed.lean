import SpeedyFormal.Atempo

/-!
# `FFmpegCommand::speed` on the fixed branch

Models `speedy-core/src/ffmpeg_wrapper.rs:215-250` at `5630049`. The builder now drops a speed that
is not positive and finite before it reaches the loops, so it returns for every `f64`. The loops
themselves are the ones in `Atempo.lean`; the four trailing `if`s became one unconditional push.
-/

namespace Speedy.FixedSpeed

open Speedy.Atempo

/-- The audio filters: both loops, then `atempo={rest}`. -/
def fixedChain (fuel : Nat) (m : Rat) : Option (List Rat) :=
  (fastLoop fuel m).bind fun p => (slowLoop fuel p.2).map fun q => p.1 ++ q.1 ++ [q.2]

/-- What `speed` adds to the command: the `setpts` divisor and the `atempo` factors. -/
structure Added where
  setpts : Option Rat
  atempo : List Rat

/-- `speed(multiplier, has_audio, _)`. `none` means a loop is still running after `fuel` tests. -/
def fixedSpeed (fuel : Nat) (v : F64) (hasAudio : Bool) : Option Added :=
  match v with
  | .nan | .posInf | .negInf => some ⟨none, []⟩
  | .fin q =>
    if ¬ 0 < q then some ⟨none, []⟩
    else if q = 1 then some ⟨none, []⟩
    else if hasAudio then (fixedChain fuel q).map fun fs => ⟨some q, fs⟩
    else some ⟨some q, []⟩

theorem pow_two_add (m n : Nat) : (2 : Rat) ^ (m + n) = 2 ^ m * 2 ^ n := by
  induction n with
  | zero => rw [Nat.add_zero, Rat.pow_zero, Rat.mul_one]
  | succ n ih => rw [← Nat.add_assoc, pow_two_succ, pow_two_succ, ih]; grind

/-! ## The simplified tail emits the same filters -/

/-- For every speed that reaches it, the new code emits exactly what the old code did, so
everything proved about `audioChain` (range, product, minimality) carries over. -/
theorem fixedChain_eq_base (n : Nat) (r : Rat) (fs : List Rat) (h1 : r ≠ 1)
    (h : fixedChain n r = some fs) : audioChain n r = some fs := by
  unfold fixedChain at h
  cases hf : fastLoop n r with
  | none => simp [hf] at h
  | some p =>
    obtain ⟨a, c⟩ := p
    cases hs : slowLoop n c with
    | none => simp [hf, hs] at h
    | some q =>
      obtain ⟨b, d⟩ := q
      simp only [hf, hs, Option.bind_some, Option.map_some, Option.some.injEq] at h
      obtain ⟨_, _, f3, f4, f5⟩ := fastLoop_spec _ _ _ _ hf
      obtain ⟨_, _, s3, s4, s5⟩ := slowLoop_spec _ _ _ _ hs
      cases n with
      | zero => simp [fastLoop] at hf
      | succ n =>
        have hb : 1 / 2 ≤ c → b = [] := fun hc => by
          have : ¬ c < 1 / 2 := by grind
          simp only [slowLoop, this, ite_false, Option.some.injEq, Prod.mk.injEq] at hs
          exact hs.1.symm
        have ha : r ≤ 2 → a = [] := fun hr => by
          have : ¬ 2 < r := by grind
          simp only [fastLoop, this, ite_false, Option.some.injEq, Prod.mk.injEq] at hf
          exact hf.1.symm
        unfold audioChain
        rw [ite_eq_right h1]
        by_cases hm : 1 / 2 ≤ r ∧ r ≤ 2
        · have ea := ha hm.2
          have ec := f5 ea
          have eb := hb (by rw [ec]; exact hm.1)
          have ed := s5 eb
          rw [ite_eq_left hm, ← h, ea, eb, ed, ec]; rfl
        · rw [ite_eq_right hm, hf]
          simp only [Option.bind_some, hs]
          by_cases hr : 2 < r
          · have hc : 1 < c := f4 fun e => by have := f5 e; grind
            have eb := hb (by grind)
            have ed := s5 eb
            have hd : ¬ d < 1 := by grind
            rw [ite_eq_left hc, ite_eq_right hd, ← h, eb]
            simp [ed]
          · have ea := ha (by grind)
            have ec := f5 ea
            have hc : ¬ 1 < c := by grind
            have hd : d < 1 := s4 fun e => by have := s5 e; grind
            rw [ite_eq_right hc, ite_eq_left hd, ← h]
            simp

theorem fixedChain_terminates_within (k : Nat) (r : Rat) (hhi : r ≤ 2 ^ (k + 1))
    (hlo : 1 ≤ r * 2 ^ (k + 1)) : ∃ fs, fixedChain (k + 1) r = some fs := by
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
  exact ⟨_, by simp only [fixedChain, hp, Option.bind_some, hq, Option.map_some]; rfl⟩

/-! ## Headline results -/

/-- Zero, negative and non-finite speeds are ignored at once: no filter, no loop. -/
theorem fixed_speed_ignores_invalid (n : Nat) (v : F64) (a : Bool)
    (h : ∀ q, v = .fin q → q ≤ 0) : fixedSpeed n v a = some ⟨none, []⟩ := by
  cases v with
  | fin q =>
    have : ¬ 0 < q := by have := h q rfl; grind
    simp only [fixedSpeed, this, not_false_eq_true, ite_true]
  | _ => rfl

/-- **`speed` returns for every input**: every rational, NaN and both infinities. -/
theorem fixed_speed_always_terminates (v : F64) (hasAudio : Bool) :
    ∃ n out, fixedSpeed n v hasAudio = some out := by
  cases v with
  | fin q =>
    by_cases hq : 0 < q
    · obtain ⟨a, ha⟩ := exists_pow_two_ge q
      obtain ⟨b, hb⟩ := exists_pow_two_ge (1 / q)
      have m1 : (2 : Rat) ^ a ≤ 2 ^ (a + b + 1) := pow_two_mono (by omega)
      have m2 : (2 : Rat) ^ b ≤ 2 ^ (a + b + 1) := pow_two_mono (by omega)
      have h1 := Rat.mul_le_mul_of_nonneg_left (Rat.le_trans hb m2) (Rat.le_of_lt hq)
      have h2 : q * (1 / q) = 1 := by grind
      obtain ⟨fs, hfs⟩ :=
        fixedChain_terminates_within (a + b) q (Rat.le_trans ha m1) (by grind)
      refine ⟨a + b + 1, ?_⟩
      simp only [fixedSpeed, hq, not_true_eq_false, ite_false]
      split
      · exact ⟨_, rfl⟩
      · split
        · exact ⟨_, by rw [hfs]; rfl⟩
        · exact ⟨_, rfl⟩
    · exact ⟨0, _, fixed_speed_ignores_invalid 0 (.fin q) hasAudio fun r hr => by
        cases hr; grind⟩
  | _ => exact ⟨0, _, rfl⟩

/-- One bound serves every `f64`: 1074 tests per loop, reached by the smallest subnormal. -/
theorem fixed_speed_terminates_within_f64 (v : F64) (hasAudio : Bool)
    (h64 : ∀ q, v = .fin q → IsF64 q) : ∃ out, fixedSpeed 1074 v hasAudio = some out := by
  cases v with
  | fin q =>
    by_cases hq : 0 < q
    · obtain ⟨m, k, hk, h1, _, h3⟩ := h64 q rfl
      have pE := pow_two_pos 1074
      have pk := pow_two_pos k
      have hm : (0 : Rat) < m := by
        have : 0 < (m : Rat) * 2 ^ k := by rw [← h3]; exact Rat.mul_pos hq pE
        exact (Rat.mul_pos_iff_of_pos_right pk).mp this
      have hm1 : (1 : Rat) ≤ m := by
        have hm' : (0 : Int) < m := Rat.intCast_lt_intCast.mp hm
        have : ((1 : Int) : Rat) ≤ m := Rat.intCast_le_intCast.mpr (by omega)
        exact this
      have hlo : 1 ≤ q * 2 ^ (1073 + 1) := by
        have a := Rat.mul_le_mul_of_nonneg_right hm1 (Rat.le_of_lt pk)
        have b : (2 : Rat) ^ 0 ≤ 2 ^ k := pow_two_mono (Nat.zero_le _)
        rw [Rat.pow_zero] at b
        show 1 ≤ q * 2 ^ 1074
        rw [h3]; grind
      have hhi : q ≤ 2 ^ (1073 + 1) := by
        have a := Rat.mul_le_mul_of_nonneg_right (Rat.le_of_lt h1) (Rat.le_of_lt pk)
        have b : (2 : Rat) ^ 53 * 2 ^ k ≤ 2 ^ 1074 * 2 ^ 1074 := by
          rw [← pow_two_add, ← pow_two_add]; exact pow_two_mono (by omega)
        show q ≤ 2 ^ 1074
        rw [← h3] at a
        exact Rat.le_of_mul_le_mul_right (Rat.le_trans a b) pE
      obtain ⟨fs, hfs⟩ := fixedChain_terminates_within 1073 q hhi hlo
      simp only [fixedSpeed, hq, not_true_eq_false, ite_false]
      split
      · exact ⟨_, rfl⟩
      · split
        · exact ⟨_, by rw [hfs]; rfl⟩
        · exact ⟨_, rfl⟩
    · exact ⟨_, fixed_speed_ignores_invalid _ (.fin q) hasAudio fun r hr => by cases hr; grind⟩
  | _ => exact ⟨_, rfl⟩

/-- A usable speed still gets legal factors that multiply to it, in the shortest chain. -/
theorem fixed_speed_sound (n : Nat) (q : Rat) (out : Added) (hq : 0 < q) (h1 : q ≠ 1)
    (h : fixedSpeed n (.fin q) true = some out) :
    out.setpts = some q ∧ prod out.atempo = q ∧ (∀ f ∈ out.atempo, 1 / 2 ≤ f ∧ f ≤ 2) ∧
      ∀ gs, (∀ f ∈ gs, 1 / 2 ≤ f ∧ f ≤ 2) → prod gs = q → out.atempo.length ≤ gs.length := by
  simp only [fixedSpeed, hq, not_true_eq_false, ite_false, h1, ite_true] at h
  cases hc : fixedChain n q with
  | none => simp [hc] at h
  | some fs =>
    simp only [hc, Option.map_some, Option.some.injEq] at h
    subst h
    have hb := fixedChain_eq_base n q fs h1 hc
    exact ⟨rfl, atempo_prod_eq n q fs hb, atempo_factors_in_range n q fs hb,
      atempo_minimal n q fs hb⟩

/-- The same call on the base commit never returned. -/
theorem base_speed_hangs_where_fixed_returns (n : Nat) (q : Rat) (h : q ≤ 0) :
    audioChain n q = none ∧ fixedSpeed n (.fin q) true = some ⟨none, []⟩ :=
  ⟨atempo_diverges_of_nonpos n q h,
    fixed_speed_ignores_invalid n _ _ fun r hr => by cases hr; exact h⟩

end Speedy.FixedSpeed
