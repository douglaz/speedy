import SpeedyFormal.FilterSafety

/-!
# `--selective-color`, LUT names and input names on the fixed branch

Models, at `5630049`:

* `validate_selective_color` (`speedy-core/src/video_processor.rs:1135-1153`), which `validate`
  calls for every Rec.709 run, presets included (`:282-284`);
* the translator `FFmpegCommand::selective_color` (`speedy-core/src/ffmpeg_wrapper.rs:417-425`);
* `lut3d`, which now uses `filter_quote` (`ffmpeg_wrapper.rs:275-279`);
* `absolutize` in front of every `ffprobe` (`ffmpeg_wrapper.rs:775-790`,
  `video_processor.rs:1046`).

The FFmpeg side is the `av_get_token` model of `FilterSafety.lean`, plus the key reader of
`av_opt_get_key_value` and the scheme test of `url_find_protocol`.
-/

namespace Speedy.FixedFilters

open Speedy.Filter

/-! ## `key=value:key=value` -/

def keyChar (c : Char) : Bool := c.isAlphanum || c = '_'

/-- FFmpeg's option list reader. `none` is "No option name near ...", or more than `n` options. -/
def readOpts : Nat → List Char → Option (List (List Char × List Char))
  | 0, _ => none
  | n + 1, s =>
    match ((s.dropWhile isWs).dropWhile keyChar).dropWhile isWs with
    | '=' :: v =>
      match getToken optTerm v with
      | (t, []) => some [((s.dropWhile isWs).takeWhile keyChar, t)]
      | (t, _ :: r) => (readOpts n r).map (((s.dropWhile isWs).takeWhile keyChar, t) :: ·)
    | _ => none

theorem keyChar_not_ws {c : Char} (h : keyChar c = true) : isWs c = false := by
  cases hw : isWs c with
  | false => rfl
  | true =>
    simp only [isWs, Bool.or_eq_true, decide_eq_true_eq] at hw
    rcases hw with ((rfl | rfl) | rfl) | rfl <;> exact absurd h (by decide)

theorem dropWhile_all {p : Char → Bool} (k r : List Char) (h : ∀ c ∈ k, p c = true) :
    (k ++ r).dropWhile p = r.dropWhile p := by
  induction k with
  | nil => rfl
  | cons c k ih =>
    rw [List.cons_append, List.dropWhile_cons, h c List.mem_cons_self]
    exact ih fun d hd => h d (List.mem_cons_of_mem _ hd)

theorem takeWhile_all {p : Char → Bool} (k r : List Char) (h : ∀ c ∈ k, p c = true) :
    (k ++ r).takeWhile p = k ++ r.takeWhile p := by
  induction k with
  | nil => rfl
  | cons c k ih =>
    rw [List.cons_append, List.takeWhile_cons, h c List.mem_cons_self]
    exact congrArg (c :: ·) (ih fun d hd => h d (List.mem_cons_of_mem _ hd))

/-- Reading `key=` puts the reader at the value. -/
theorem read_key (k v : List Char) (hne : k ≠ []) (hk : ∀ c ∈ k, keyChar c = true) :
    (((k ++ '=' :: v).dropWhile isWs).dropWhile keyChar).dropWhile isWs = '=' :: v ∧
      ((k ++ '=' :: v).dropWhile isWs).takeWhile keyChar = k := by
  have h0 : (k ++ '=' :: v).dropWhile isWs = k ++ '=' :: v := by
    apply dropWhile_head
    intro c hc
    cases k with
    | nil => exact absurd rfl hne
    | cons a k => simp at hc; subst hc; exact keyChar_not_ws (hk a List.mem_cons_self)
  rw [h0, dropWhile_all k _ hk, takeWhile_all k _ hk]
  refine ⟨rfl, ?_⟩
  rw [List.takeWhile_cons]
  simp [show keyChar '=' = false by decide]

theorem readOpts_last (n : Nat) (k v t : List Char) (hne : k ≠ [])
    (hk : ∀ c ∈ k, keyChar c = true) (hv : getToken optTerm v = (t, [])) :
    readOpts (n + 1) (k ++ '=' :: v) = some [(k, t)] := by
  obtain ⟨a, b⟩ := read_key k v hne hk
  rw [readOpts, a, b]; simp only [hv]

theorem readOpts_more (n : Nat) (k v t : List Char) (d : Char) (r : List Char) (hne : k ≠ [])
    (hk : ∀ c ∈ k, keyChar c = true) (hv : getToken optTerm v = (t, d :: r)) :
    readOpts (n + 1) (k ++ '=' :: v) = (readOpts n r).map ((k, t) :: ·) := by
  obtain ⟨a, b⟩ := read_key k v hne hk
  rw [readOpts, a, b]; simp only [hv]

/-- A value with nothing to unescape and no space at either end is read as itself. -/
theorem getToken_plain (v rest : List Char) (hp : ∀ c ∈ v, optTerm c = false ∧ c ≠ '\'' ∧ c ≠ '\\')
    (he : NoEdgeSpace v) (hr : rest = [] ∨ ∃ r, rest = ':' :: r) :
    getToken optTerm (v ++ rest) = (v, rest) := by
  have hc : Closed optTerm v v := closed_plain v hp
  have key : (scan optTerm false (v ++ rest)).out = v ∧
      (scan optTerm false (v ++ rest)).rest = rest := by
    rcases hr with rfl | ⟨r, rfl⟩
    · simpa using closed_end hc
    · exact closed_stop hc ':' r (by decide)
  have hd : (v ++ rest).dropWhile isWs = v ++ rest := by
    apply dropWhile_head
    intro c h
    cases v with
    | nil =>
      rcases hr with rfl | ⟨r, rfl⟩
      · simp at h
      · simp at h; subst h; decide
    | cons a v => exact he.1 c (by simpa using h)
  unfold getToken
  rw [hd]
  simp only [key.2]
  rw [text_eq _ (by rw [key.1]; exact he.2), key.1]

/-! ## Splitting and joining on one character -/

/-- `str::split(d)` -/
def splitC (d : Char) : List Char → List (List Char)
  | [] => [[]]
  | c :: cs =>
    if c = d then [] :: splitC d cs
    else match splitC d cs with
      | [] => [[c]]
      | x :: xs => (c :: x) :: xs

def joinC (d : Char) : List (List Char) → List Char
  | [] => []
  | [x] => x
  | x :: y :: r => x ++ d :: joinC d (y :: r)

/-- `str::split_once(d)` -/
def splitOnce (d : Char) : List Char → Option (List Char × List Char)
  | [] => none
  | c :: cs => if c = d then some ([], cs) else (splitOnce d cs).map fun p => (c :: p.1, p.2)

theorem splitC_ne_nil (d : Char) (s : List Char) : splitC d s ≠ [] := by
  cases s with
  | nil => simp [splitC]
  | cons c cs => unfold splitC; split <;> (try split) <;> simp

theorem joinC_splitC (d : Char) (s : List Char) : joinC d (splitC d s) = s := by
  induction s with
  | nil => rfl
  | cons c cs ih =>
    unfold splitC
    have hne := splitC_ne_nil d cs
    cases h : splitC d cs with
    | nil => exact absurd h hne
    | cons x xs =>
      rw [h] at ih
      split
      · rename_i hc; subst hc; simp only [joinC, List.nil_append, ih]
      · cases xs with
        | nil => simp only [joinC] at ih ⊢; rw [ih]
        | cons y ys => simp only [joinC, List.cons_append] at ih ⊢; rw [ih]

theorem splitC_plain (d : Char) (x : List Char) (h : d ∉ x) : splitC d x = [x] := by
  induction x with
  | nil => rfl
  | cons c x ih =>
    simp only [List.mem_cons, not_or] at h
    rw [splitC, ite_eq_right (fun e => h.1 e.symm), ih h.2]

theorem splitC_append (d : Char) (x r : List Char) (h : d ∉ x) :
    splitC d (x ++ d :: r) = x :: splitC d r := by
  induction x with
  | nil => simp [splitC]
  | cons c x ih =>
    simp only [List.mem_cons, not_or] at h
    rw [List.cons_append, splitC, ite_eq_right (fun e => h.1 e.symm), ih h.2]

theorem splitC_joinC (d : Char) (l : List (List Char)) (hne : l ≠ []) (h : ∀ x ∈ l, d ∉ x) :
    splitC d (joinC d l) = l := by
  induction l with
  | nil => exact absurd rfl hne
  | cons x l ih =>
    cases l with
    | nil => exact splitC_plain d x (h x List.mem_cons_self)
    | cons y r =>
      rw [joinC, splitC_append d x _ (h x List.mem_cons_self),
        ih (by simp) fun z hz => h z (List.mem_cons_of_mem _ hz)]

theorem splitOnce_spec (d : Char) (s a b : List Char) (h : splitOnce d s = some (a, b)) :
    s = a ++ d :: b := by
  induction s generalizing a with
  | nil => simp [splitOnce] at h
  | cons c cs ih =>
    unfold splitOnce at h
    split at h
    · rename_i hc; subst hc; cases h; rfl
    · cases hr : splitOnce d cs with
      | none => simp [hr] at h
      | some p =>
        obtain ⟨x, y⟩ := p
        simp only [hr, Option.map_some, Option.some.injEq, Prod.mk.injEq] at h
        obtain ⟨rfl, rfl⟩ := h
        rw [ih x hr]; rfl

theorem splitOnce_append (d : Char) (a b : List Char) (h : d ∉ a) :
    splitOnce d (a ++ d :: b) = some (a, b) := by
  induction a with
  | nil => simp [splitOnce]
  | cons c a ih =>
    simp only [List.mem_cons, not_or] at h
    rw [List.cons_append, splitOnce, ite_eq_right (fun e => h.1 e.symm), ih h.2]; rfl

/-! ## `v.parse::<f32>()` within `-1.0..=1.0` -/

def unsign : List Char → List Char
  | [] => []
  | c :: t => if c = '+' ∨ c = '-' then t else c :: t

def natOf (ds : List Char) : Nat := ds.foldl (fun n c => 10 * n + (c.toNat - 48)) 0

/-- `.digits` after the integer part, if there is a point; and what follows. -/
def frac : List Char → List Char × List Char
  | [] => ([], [])
  | c :: t => if c = '.' then (t.takeWhile Char.isDigit, t.dropWhile Char.isDigit) else ([], c :: t)

/-- Absolute value `n * 10 ^ up / 10 ^ down`. -/
structure Dec where
  n : Nat
  up : Nat
  down : Nat

/-- Rust's decimal grammar: sign, digits with an optional point (at least one digit), optional
signed exponent. `inf`, `infinity` and `nan` also parse in Rust, but the range test then rejects
them, so they are left out here. -/
def parseDec (s : List Char) : Option Dec :=
  let u := unsign s
  let ip := u.takeWhile Char.isDigit
  let f := frac (u.dropWhile Char.isDigit)
  if ip = [] ∧ f.1 = [] then none
  else match f.2 with
    | [] => some ⟨natOf (ip ++ f.1), 0, f.1.length⟩
    | c :: t =>
      if (c = 'e' ∨ c = 'E') ∧ unsign t ≠ [] ∧ (unsign t).all Char.isDigit = true then
        if t.head? = some '-' then some ⟨natOf (ip ++ f.1), 0, f.1.length + natOf (unsign t)⟩
        else some ⟨natOf (ip ++ f.1), natOf (unsign t), f.1.length⟩
      else none

/-- In range after rounding to `f32`: decimals up to `1 + 2^-24` round to `1.0` (ties go to even).
FFmpeg reads the same text into a `float` and applies the same limits. -/
def Dec.inUnit (d : Dec) : Bool := decide (d.n * 10 ^ d.up * 2 ^ 24 ≤ (2 ^ 24 + 1) * 10 ^ d.down)

/-- `v.parse().is_ok_and(|v: f32| (-1.0..=1.0).contains(&v))` -/
def inBounds (v : List Char) : Bool :=
  match parseDec v with
  | none => false
  | some d => d.inUnit

def numChar (c : Char) : Bool :=
  c.isDigit || c = '+' || c = '-' || c = '.' || c = 'e' || c = 'E'

theorem mem_takeWhile {p : Char → Bool} {c : Char} {l : List Char} (h : c ∈ l.takeWhile p) :
    p c = true := by
  induction l with
  | nil => cases h
  | cons a l ih =>
    rw [List.takeWhile_cons] at h
    split at h
    · rename_i ha
      rcases List.mem_cons.mp h with rfl | h
      · exact ha
      · exact ih h
    · cases h

theorem mem_split {p : Char → Bool} {c : Char} {l : List Char} (h : c ∈ l) :
    p c = true ∨ c ∈ l.dropWhile p := by
  rw [← List.takeWhile_append_dropWhile (p := p) (l := l)] at h
  rcases List.mem_append.mp h with h | h
  · exact Or.inl (mem_takeWhile h)
  · exact Or.inr h

theorem mem_unsign {c : Char} {l : List Char} (h : c ∈ l) :
    c = '+' ∨ c = '-' ∨ c ∈ unsign l := by
  cases l with
  | nil => cases h
  | cons a l =>
    show c = '+' ∨ c = '-' ∨ c ∈ (if a = '+' ∨ a = '-' then l else a :: l)
    split
    · rename_i ha
      rcases List.mem_cons.mp h with rfl | h
      · rcases ha with ha | ha <;> simp [ha]
      · exact Or.inr (Or.inr h)
    · exact Or.inr (Or.inr h)

theorem mem_frac {c : Char} {l : List Char} (h : c ∈ l) :
    c = '.' ∨ c.isDigit = true ∨ c ∈ (frac l).2 := by
  cases l with
  | nil => cases h
  | cons a l =>
    show c = '.' ∨ c.isDigit = true ∨
      c ∈ (if a = '.' then (l.takeWhile Char.isDigit, l.dropWhile Char.isDigit) else ([], a :: l)).2
    split
    · rename_i ha
      rcases List.mem_cons.mp h with rfl | h
      · exact Or.inl ha
      · exact Or.inr (mem_split h)
    · exact Or.inr (Or.inr h)

/-- An accepted value is made of digits, signs, points and exponent letters only. -/
theorem inBounds_chars (v : List Char) (h : inBounds v = true) :
    v ≠ [] ∧ ∀ c ∈ v, numChar c = true := by
  constructor
  · rintro rfl; exact absurd h (by decide)
  intro c hc
  have num : c.isDigit = true ∨ c = '+' ∨ c = '-' ∨ c = '.' ∨ c = 'e' ∨ c = 'E' →
      numChar c = true := by
    simp only [numChar, Bool.or_eq_true, decide_eq_true_eq]; grind
  apply num
  rcases mem_unsign hc with h1 | h1 | h1
  · grind
  · grind
  rcases mem_split (p := Char.isDigit) h1 with h2 | h2
  · grind
  rcases mem_frac h2 with h3 | h3 | h3
  · grind
  · grind
  unfold inBounds parseDec at h
  simp only at h
  split at h
  · cases h
  rename_i d hd
  split at hd
  · cases hd
  split at hd
  · rename_i he; rw [he] at h3; cases h3
  · rename_i x t he
    rw [he] at h3
    split at hd
    · rename_i hx
      rcases List.mem_cons.mp h3 with rfl | h4
      · grind
      · rcases mem_unsign h4 with h5 | h5 | h5
        · grind
        · grind
        · exact Or.inl (List.all_eq_true.mp hx.2.2 c h5)
    · cases hd

/-- None of the characters that mean something to either parser. -/
theorem numChar_plain {c : Char} (h : numChar c = true) :
    graphTerm c = false ∧ optTerm c = false ∧ isWs c = false ∧ c ≠ '\'' ∧ c ≠ '\\' ∧ c ≠ ',' ∧
      c ≠ ':' ∧ c ≠ '=' ∧ c ≠ ' ' := by
  have ne : ∀ d, numChar d = false → c ≠ d := fun d hd e => by rw [e, hd] at h; cases h
  have a1 := ne '[' (by decide)
  have a2 := ne ']' (by decide)
  have a3 := ne ',' (by decide)
  have a4 := ne ';' (by decide)
  have a5 := ne ':' (by decide)
  have a6 := ne ' ' (by decide)
  have a7 := ne '\n' (by decide)
  have a8 := ne '\t' (by decide)
  have a9 := ne '\r' (by decide)
  refine ⟨?_, ?_, ?_, ne _ (by decide), ne _ (by decide), a3, a5, ne _ (by decide), a6⟩
  · simp [graphTerm, a1, a2, a3, a4]
  · simp [optTerm, a5]
  · simp [isWs, a6, a7, a8, a9]

/-! ## The validator -/

/-- `RANGES` -/
def ranges : List (List Char) :=
  [c!"reds", c!"yellows", c!"greens", c!"cyans", c!"blues", c!"magentas", c!"whites",
    c!"neutrals", c!"blacks"]

def validEntry (e : List Char) : Bool :=
  match splitOnce '=' e with
  | none => false
  | some (range, values) =>
    ranges.contains range && (splitC ':' values).length == 4 && (splitC ':' values).all inBounds

/-- `validate_selective_color(spec).is_ok()` -/
def validSpec (spec : List Char) : Bool := (splitC ',' spec).all validEntry

/-- A colour range and its values, as text. -/
abbrev Adj := List Char × List (List Char)

def Adj.Ok (e : Adj) : Prop :=
  e.1 ∈ ranges ∧ e.2.length = 4 ∧ ∀ v ∈ e.2, inBounds v = true

/-- `range=c:m:y:k` -/
def Adj.render (e : Adj) : List Char := e.1 ++ '=' :: joinC ':' e.2

theorem range_chars : ∀ r ∈ ranges, r ≠ [] ∧ ∀ c ∈ r,
    keyChar c = true ∧ graphTerm c = false ∧ c ≠ '\'' ∧ c ≠ '\\' ∧ c ≠ ',' ∧ c ≠ ':' ∧ c ≠ '=' := by
  decide

theorem validEntry_iff (x : List Char) : validEntry x = true ↔ ∃ e : Adj, e.Ok ∧ x = e.render := by
  constructor
  · intro h
    unfold validEntry at h
    cases hs : splitOnce '=' x with
    | none => simp [hs] at h
    | some p =>
      obtain ⟨r, vs⟩ := p
      simp only [hs, Bool.and_eq_true, List.contains_iff_mem, beq_iff_eq, List.all_eq_true] at h
      refine ⟨(r, splitC ':' vs), ⟨h.1.1, h.1.2, h.2⟩, ?_⟩
      simp only [Adj.render, joinC_splitC]
      exact splitOnce_spec _ _ _ _ hs
  · rintro ⟨⟨r, vs⟩, ⟨h1, h2, h3⟩, rfl⟩
    have hne : vs ≠ [] := by rintro rfl; simp at h2
    have hs : splitC ':' (joinC ':' vs) = vs := splitC_joinC ':' vs hne fun v hv hm =>
      (numChar_plain ((inBounds_chars v (h3 v hv)).2 _ hm)).2.2.2.2.2.2.1 rfl
    have ho := splitOnce_append '=' r (joinC ':' vs) fun hm =>
      ((range_chars r h1).2 _ hm).2.2.2.2.2.2 rfl
    unfold validEntry Adj.render
    rw [ho]
    simp only [hs, Bool.and_eq_true, List.contains_iff_mem, beq_iff_eq, List.all_eq_true]
    exact ⟨⟨h1, h2⟩, h3⟩

theorem mem_joinC {d c : Char} {l : List (List Char)} (h : c ∈ joinC d l) :
    c = d ∨ ∃ x ∈ l, c ∈ x := by
  induction l with
  | nil => cases h
  | cons x l ih =>
    cases l with
    | nil => exact Or.inr ⟨x, List.mem_cons_self, h⟩
    | cons y r =>
      simp only [joinC, List.mem_append, List.mem_cons] at h
      rcases h with h | h | h
      · exact Or.inr ⟨x, List.mem_cons_self, h⟩
      · exact Or.inl h
      · rcases ih h with h | ⟨z, hz, h⟩
        · exact Or.inl h
        · exact Or.inr ⟨z, List.mem_cons_of_mem _ hz, h⟩

theorem render_no_comma (e : Adj) (h : e.Ok) : ',' ∉ e.render := by
  intro hm
  simp only [Adj.render, List.mem_append, List.mem_cons] at hm
  rcases hm with hm | hm | hm
  · exact ((range_chars e.1 h.1).2 _ hm).2.2.2.2.1 rfl
  · exact absurd hm (by decide)
  · rcases mem_joinC hm with hm | ⟨v, hv, hm⟩
    · exact absurd hm (by decide)
    · exact (numChar_plain ((inBounds_chars v (h.2.2 v hv)).2 _ hm)).2.2.2.2.2.1 rfl

/-- **Malformed specs are rejected.** The validator accepts exactly the documented syntax: a
non-empty comma list of `range=c:m:y:k` with a known range and four numbers from -1 to 1. -/
theorem selective_color_valid_iff (spec : List Char) :
    validSpec spec = true ↔
      ∃ es : List Adj, es ≠ [] ∧ (∀ e ∈ es, e.Ok) ∧ spec = joinC ',' (es.map Adj.render) := by
  constructor
  · intro h
    have key : ∀ l : List (List Char), (∀ x ∈ l, validEntry x = true) →
        ∃ es : List Adj, (∀ e ∈ es, e.Ok) ∧ l = es.map Adj.render := by
      intro l
      induction l with
      | nil => intro _; exact ⟨[], by simp, rfl⟩
      | cons x l ih =>
        intro hl
        obtain ⟨es, h1, h2⟩ := ih fun y hy => hl y (List.mem_cons_of_mem _ hy)
        obtain ⟨e, h3, h4⟩ := (validEntry_iff x).mp (hl x List.mem_cons_self)
        refine ⟨e :: es, fun a ha => ?_, by rw [List.map_cons, ← h2, ← h4]⟩
        rcases List.mem_cons.mp ha with rfl | ha
        · exact h3
        · exact h1 a ha
    obtain ⟨es, h1, h2⟩ := key _ (List.all_eq_true.mp h)
    refine ⟨es, ?_, h1, by rw [← h2, joinC_splitC]⟩
    rintro rfl
    exact splitC_ne_nil ',' spec h2
  · rintro ⟨es, hne, h1, rfl⟩
    unfold validSpec
    rw [splitC_joinC ',' _ (by simpa using hne) (by
      intro x hx
      obtain ⟨e, he, rfl⟩ := List.mem_map.mp hx
      exact render_no_comma e (h1 e he))]
    rw [List.all_eq_true]
    intro x hx
    obtain ⟨e, he, rfl⟩ := List.mem_map.mp hx
    exact (validEntry_iff _).mpr ⟨e, h1 e he, rfl⟩

/-- The specs of the Rust test `malformed_selective_color_is_rejected`, and a few more. -/
theorem malformed_examples_rejected :
    ∀ s ∈ [c!"", c!"reds", c!"pinks=0:0:0:0", c!"reds=0:0:0", c!"reds=0:0:0:2", c!"reds=0:0:0:nan",
        c!"reds=0:0:0:0,hflip", c!"reds=0:0:0:0,", c!"reds=0:0:0:0:0", c!"reds=0:0:0:",
        c!"reds=0:0:0:0'", c!"reds=0:0:0:0;hflip", c!"reds=0:0:0:-1.01", c!"reds=0:0:0:1e1",
        c!" reds=0:0:0:0"],
      validSpec s = false := by decide

/-- The documented example, the `portrait` preset, and the less common number forms. -/
theorem documented_examples_accepted :
    ∀ s ∈ [c!"reds=0.1:0:-0.1:0,blues=-0.1:0:0.1:0", c!"reds=0:-0.05:0.05:0",
        c!"blacks=+1:-1.0:.5:5.e-1"],
      validSpec s = true := by decide

/-! ## The translator -/

/-- `str::replace` with a one-character pattern. -/
def replaceC (d : Char) (r s : List Char) : List Char :=
  s.flatMap fun c => if c = d then r else [c]

/-- The three replacements, in the order the code applies them. -/
def options (config : List Char) : List Char :=
  replaceC ',' c!"':" (replaceC '=' c!"='" (replaceC ':' c!" " config))

/-- The filter text pushed by `FFmpegCommand::selective_color`. -/
def selectiveColor (config : List Char) : List Char :=
  c!"selectivecolor=" ++ (options config ++ ['\''])

theorem options_append (a b : List Char) : options (a ++ b) = options a ++ options b := by
  simp only [options, replaceC, List.flatMap_append]

theorem options_plain (s : List Char) (h : ∀ c ∈ s, c ≠ ',' ∧ c ≠ ':' ∧ c ≠ '=') :
    options s = s := by
  induction s with
  | nil => rfl
  | cons c s ih =>
    obtain ⟨h1, h2, h3⟩ := h c List.mem_cons_self
    have hc : options [c] = [c] := by simp [options, replaceC, h1, h2, h3]
    rw [show c :: s = [c] ++ s from rfl, options_append, hc,
      ih fun d hd => h d (List.mem_cons_of_mem _ hd)]

theorem options_comma (s : List Char) : options (',' :: s) = '\'' :: ':' :: options s := by
  rw [show ',' :: s = [','] ++ s from rfl, options_append]; rfl

theorem options_equals (s : List Char) : options ('=' :: s) = '=' :: '\'' :: options s := by
  rw [show '=' :: s = ['='] ++ s from rfl, options_append]; rfl

theorem options_colon (s : List Char) : options (':' :: s) = ' ' :: options s := by
  rw [show ':' :: s = [':'] ++ s from rfl, options_append]; rfl

theorem options_values (vs : List (List Char)) (h : ∀ v ∈ vs, inBounds v = true) :
    options (joinC ':' vs) = joinC ' ' vs := by
  have hv : ∀ v, inBounds v = true → options v = v := fun v hv => options_plain v fun c hc => by
    have := numChar_plain ((inBounds_chars v hv).2 c hc); grind
  induction vs with
  | nil => rfl
  | cons v vs ih =>
    cases vs with
    | nil => exact hv v (h v List.mem_cons_self)
    | cons y r =>
      rw [joinC, joinC, options_append, options_colon, hv v (h v List.mem_cons_self),
        ih fun x hx => h x (List.mem_cons_of_mem _ hx)]

/-- `range='c m y k'`, as emitted. -/
def Adj.quoted (e : Adj) : List Char := e.1 ++ '=' :: '\'' :: (joinC ' ' e.2 ++ ['\''])
/-- `range=c m y k`, as the graph parser hands it on. -/
def Adj.bare (e : Adj) : List Char := e.1 ++ '=' :: joinC ' ' e.2

theorem options_render (e : Adj) (h : e.Ok) : options e.render ++ ['\''] = e.quoted := by
  have h1 : options e.1 = e.1 := options_plain _ fun c hc => by
    have := (range_chars e.1 h.1).2 c hc; grind
  rw [Adj.render, options_append, options_equals, options_values _ h.2.2, h1, Adj.quoted]
  simp

/-- The translator turns the documented syntax into FFmpeg's. -/
theorem options_spec (es : List Adj) (hne : es ≠ []) (h : ∀ e ∈ es, e.Ok) :
    options (joinC ',' (es.map Adj.render)) ++ ['\''] = joinC ':' (es.map Adj.quoted) := by
  induction es with
  | nil => exact absurd rfl hne
  | cons e es ih =>
    cases es with
    | nil => exact options_render e (h e List.mem_cons_self)
    | cons f fs =>
      have ih' := ih (by simp) fun x hx => h x (List.mem_cons_of_mem _ hx)
      simp only [List.map_cons, joinC] at ih' ⊢
      rw [options_append, options_comma, ← options_render e (h e List.mem_cons_self), ← ih']
      simp

/-! ## What FFmpeg reads -/

theorem closed_quoted (v : List Char) (h : '\'' ∉ v) :
    Closed graphTerm ('\'' :: (v ++ ['\''])) v := by
  have := sdrQuote_closed v
  have e : sdrQuote v = '\'' :: (v ++ ['\'']) := by
    unfold sdrQuote
    congr 2
    induction v with
    | nil => rfl
    | cons c v ih =>
      simp only [List.mem_cons, not_or] at h
      rw [List.flatMap_cons, ih h.2 (sdrQuote_closed v), ite_eq_right (fun e => h.1 e.symm)]; rfl
  rwa [e] at this

/-- Characters of a rendered value list: number characters and the separating spaces. -/
theorem values_chars (e : Adj) (h : e.Ok) :
    ∀ c ∈ joinC ' ' e.2, optTerm c = false ∧ c ≠ '\'' ∧ c ≠ '\\' := by
  intro c hc
  rcases mem_joinC hc with rfl | ⟨v, hv, hm⟩
  · decide
  · have := numChar_plain ((inBounds_chars v (h.2.2 v hv)).2 c hm); grind

theorem quoted_closed (e : Adj) (h : e.Ok) : Closed graphTerm e.quoted e.bare := by
  have h1 : Closed graphTerm e.1 e.1 := closed_plain _ fun c hc => by
    have := (range_chars e.1 h.1).2 c hc; grind
  have h2 : Closed graphTerm ['='] ['='] := closed_plain _ (by decide)
  have h3 := closed_quoted (joinC ' ' e.2) fun hm => (values_chars e h _ hm).2.1 rfl
  exact closed_append h1 (closed_append h2 h3)

theorem closed_joinC (es : List Adj) (h : ∀ e ∈ es, e.Ok) :
    Closed graphTerm (joinC ':' (es.map Adj.quoted)) (joinC ':' (es.map Adj.bare)) := by
  induction es with
  | nil => exact closed_nil _
  | cons e es ih =>
    cases es with
    | nil => exact quoted_closed e (h e List.mem_cons_self)
    | cons f fs =>
      have ih' := ih fun x hx => h x (List.mem_cons_of_mem _ hx)
      have hc : Closed graphTerm [':'] [':'] := closed_plain _ (by decide)
      exact closed_append (quoted_closed e (h e List.mem_cons_self)) (closed_append hc ih')

theorem getLast?_joinC (d : Char) (l : List (List Char)) (hne : ∀ x ∈ l, x ≠ []) (c : Char)
    (h : (joinC d l).getLast? = some c) : ∃ x ∈ l, c ∈ x := by
  induction l with
  | nil => cases h
  | cons x l ih =>
    cases l with
    | nil => exact ⟨x, List.mem_cons_self, List.mem_of_getLast? h⟩
    | cons y r =>
      have hj : joinC d (y :: r) ≠ [] := by
        have := hne y (by simp)
        cases r <;> simp [joinC, this]
      have e : joinC d (x :: y :: r) = (x ++ [d]) ++ joinC d (y :: r) := by simp [joinC]
      rw [e, List.getLast?_append] at h
      cases hl : (joinC d (y :: r)).getLast? with
      | none => exact absurd (List.getLast?_eq_none_iff.mp hl) hj
      | some b =>
        rw [hl] at h
        obtain ⟨z, hz, hm⟩ := ih (fun z hz => hne z (List.mem_cons_of_mem _ hz)) (by
          rw [hl]; simpa using h)
        exact ⟨z, List.mem_cons_of_mem _ hz, hm⟩

theorem values_no_edge_space (e : Adj) (h : e.Ok) : NoEdgeSpace (joinC ' ' e.2) := by
  have ws : ∀ c, (∃ v ∈ e.2, c ∈ v) → isWs c = false := fun c ⟨v, hv, hm⟩ =>
    (numChar_plain ((inBounds_chars v (h.2.2 v hv)).2 c hm)).2.2.1
  refine ⟨fun c hc => ?_, fun c hc => ws c (getLast?_joinC _ _
    (fun v hv => (inBounds_chars v (h.2.2 v hv)).1) c hc)⟩
  obtain ⟨_, vs⟩ := e
  cases vs with
  | nil => cases hc
  | cons v vs =>
    have hv := (inBounds_chars v (h.2.2 v List.mem_cons_self)).1
    cases v with
    | nil => exact absurd rfl hv
    | cons a v =>
      refine ws c ⟨a :: v, List.mem_cons_self, ?_⟩
      cases vs <;> simp [joinC] at hc <;> simp [hc]

theorem readOpts_bare (es : List Adj) (hne : es ≠ []) (h : ∀ e ∈ es, e.Ok) :
    readOpts es.length (joinC ':' (es.map Adj.bare)) =
      some (es.map fun e => (e.1, joinC ' ' e.2)) := by
  induction es with
  | nil => exact absurd rfl hne
  | cons e es ih =>
    have he := h e List.mem_cons_self
    obtain ⟨r1, r2⟩ := range_chars e.1 he.1
    have hk : ∀ c ∈ e.1, keyChar c = true := fun c hc => (r2 c hc).1
    have tok := fun rest hr => getToken_plain (joinC ' ' e.2) rest (values_chars e he)
      (values_no_edge_space e he) hr
    cases es with
    | nil =>
      have t := tok [] (Or.inl rfl)
      rw [List.append_nil] at t
      exact readOpts_last 0 e.1 _ _ r1 hk t
    | cons f fs =>
      have ih' := ih (by simp) fun x hx => h x (List.mem_cons_of_mem _ hx)
      have t := tok (':' :: joinC ':' ((f :: fs).map Adj.bare)) (Or.inr ⟨_, rfl⟩)
      have r := readOpts_more (f :: fs).length e.1 _ _ _ _ r1 hk t
      rw [ih'] at r
      simp only [List.map_cons, joinC, Adj.bare, List.length_cons, List.append_assoc,
        List.cons_append] at r ⊢
      exact r

/-- **Selective color works as documented.** For every accepted spec there are adjustments `es` that
it spells, and what speedy emits

1. is one filter: the graph parser stops exactly at the delimiter written after it, so no `,` `;`
   `[` `]` or quote in it is left unprotected;
2. is read by the option parser as one option per range, holding exactly the four values, separated
   by the spaces `sscanf("%f %f %f %f")` wants. -/
theorem selective_color_sound (spec : List Char) (h : validSpec spec = true) :
    ∃ es : List Adj, es ≠ [] ∧ (∀ e ∈ es, e.Ok) ∧ spec = joinC ',' (es.map Adj.render) ∧
      ∃ args, (∀ d rest, graphTerm d = true →
          (scan graphTerm false (selectiveColor spec ++ d :: rest)).out =
              c!"selectivecolor=" ++ args ∧
            (scan graphTerm false (selectiveColor spec ++ d :: rest)).rest = d :: rest) ∧
        readOpts es.length args = some (es.map fun e => (e.1, joinC ' ' e.2)) ∧
        ∀ e ∈ es, splitC ' ' (joinC ' ' e.2) = e.2 := by
  obtain ⟨es, hne, hok, rfl⟩ := (selective_color_valid_iff spec).mp h
  refine ⟨es, hne, hok, rfl, joinC ':' (es.map Adj.bare), fun d rest hd => ?_,
    readOpts_bare es hne hok, fun e he => ?_⟩
  · have hp : Closed graphTerm c!"selectivecolor=" c!"selectivecolor=" := closed_plain _ (by decide)
    have hc := closed_append hp (closed_joinC es hok)
    rw [← options_spec es hne hok] at hc
    exact closed_stop hc d rest hd
  · obtain ⟨_, h2, h3⟩ := hok e he
    refine splitC_joinC ' ' e.2 (by intro e0; simp [e0] at h2) fun v hv hm => ?_
    exact (numChar_plain ((inBounds_chars v (h3 v hv)).2 _ hm)).2.2.2.2.2.2.2.2 rfl

/-- The two specs that always failed on the base commit, as emitted now. -/
theorem documented_examples_emitted :
    selectiveColor c!"reds=0.1:0:-0.1:0,blues=-0.1:0:0.1:0" =
        c!"selectivecolor=reds='0.1 0 -0.1 0':blues='-0.1 0 0.1 0'" ∧
      selectiveColor c!"reds=0:-0.05:0.05:0" = c!"selectivecolor=reds='0 -0.05 0.05 0'" := by
  decide

/-- The builder method alone does not check its argument: a library caller that skips
`VideoProcessor` can still end the filter early. `validSpec` is what makes the route safe. -/
theorem builder_without_validation_injects :
    validSpec c!"reds=0';hflip" = false ∧
      (scan graphTerm false (selectiveColor c!"reds=0';hflip")).rest = c!";hflip'" := by decide

/-! ## LUT names (finding 6) -/

/-- The filter text pushed by `FFmpegCommand::lut3d`. -/
def lut3d (name : List Char) : List Char := c!"lut3d=file=" ++ filterQuote name

/-- **LUT names are taken literally.** For every name, the filter ends where speedy ends it. For
every name without a space at either end, the option parser gets one option `file` holding exactly
that name: `:`, `'`, `\`, `,`, `;`, `[`, `]` and inner spaces included. -/
theorem fixed_lut_escape_safe (name : List Char) :
    (∀ d rest, graphTerm d = true →
      (scan graphTerm false (lut3d name ++ d :: rest)).out =
          c!"lut3d=" ++ (c!"file=" ++ optEscape name) ∧
        (scan graphTerm false (lut3d name ++ d :: rest)).rest = d :: rest) ∧
    (NoEdgeSpace name → readOpts 1 (c!"file=" ++ optEscape name) = some [(c!"file", name)]) := by
  constructor
  · intro d rest hd
    have hp : Closed graphTerm c!"lut3d=file=" c!"lut3d=file=" := closed_plain _ (by decide)
    exact closed_stop (closed_append hp (filterQuote_closed name)) d rest hd
  · intro hn
    have t := (filterQuote_roundtrip name [] hn (Or.inl rfl)).2
    rw [List.append_nil] at t
    exact readOpts_last 0 c!"file" (optEscape name) name (by decide) (by decide) t

/-- The names from finding 6, end to end. -/
theorem fixed_lut_examples :
    ∀ name ∈ [c!"x:y.cube", c!"it's.cube", c!"a\\b.cube", c!"id.cube:interp=nearest",
        c!"a,b;c[d].cube"],
      readOpts 1 ((scan graphTerm false (lut3d name)).out.drop 6) = some [(c!"file", name)] := by
  decide

/-! ## Input names (finding 9) -/

def schemeChar (c : Char) : Bool := c.isAlphanum || c = '+' || c = '-' || c = '.'

/-- `url_find_protocol`: a leading run of scheme characters followed by `:` names a protocol. -/
def readAsUrl (s : List Char) : Bool := (s.dropWhile schemeChar).head? = some ':'

/-- `absolutize` on Unix, up to the removal of `.` components, which never touches the first `/`. -/
def absolute (cwd name : List Char) : List Char :=
  if name.head? = some '/' then name else cwd ++ '/' :: name

/-- A probed path is never taken for a URL, whatever the file is called. -/
theorem fixed_input_name_is_not_a_url (cwd name : List Char) (h : cwd.head? = some '/') :
    readAsUrl (absolute cwd name) = false := by
  have key : ∀ s : List Char, s.head? = some '/' → readAsUrl s = false := by
    intro s hs
    cases s with
    | nil => cases hs
    | cons c s =>
      simp only [List.head?_cons, Option.some.injEq] at hs
      subst hs
      simp [readAsUrl, show schemeChar '/' = false by decide]
  unfold absolute
  split
  · rename_i hn; exact key name hn
  · refine key _ ?_
    cases cwd with
    | nil => cases h
    | cons c cwd => simpa using h

/-- The raw name the base commit passed to `ffprobe` was. -/
theorem base_relative_colon_name_is_a_url : readAsUrl c!"12:30.mp4" = true := by decide

end Speedy.FixedFilters
