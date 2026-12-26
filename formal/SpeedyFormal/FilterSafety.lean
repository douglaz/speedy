/-!
# Filtergraph quoting and output-path safety

The parser half is a model of FFmpeg's `av_get_token` (`libavutil/avstring.c`), which both the
filtergraph parser (terminators `[ ] , ;`) and the option parser (terminator `:`) use, one after
the other. The producer half is speedy's two quoting functions:

* `filterQuote`: `color::filter_quote` (`speedy-core/src/color.rs:204-222`), HDR route;
* `sdrQuote`: the escape inside `FFmpegCommand::lut3d` (`ffmpeg_wrapper.rs:282-286`), Rec.709 route.

The path half models what an `ffmpeg -y` run does to the files behind the paths it is given.

This module describes the base commit `abf8884`, before the fixes; line numbers are from there. The
fixed code is in `FixedPaths.lean` and `FixedFilters.lean`.
-/

namespace Speedy.Filter

/-- `c!"abc"` is the character list `['a', 'b', 'c']`, which `decide` can evaluate directly. -/
syntax:max "c!" noWs str : term
macro_rules
  | `(c!$s:str) => do
    let cs := s.getString.toList.toArray.map Lean.Syntax.mkCharLit
    `(([$cs,*] : List Char))

/-! ## `av_get_token` -/

/-- Raw token, length of its prefix protected from trailing-space trimming, unread input. -/
structure Tok where
  out : List Char
  prot : Option Nat
  rest : List Char
  deriving DecidableEq

def push (c : Char) (t : Tok) : Tok := ⟨c :: t.out, t.prot.map (· + 1), t.rest⟩
def pushProt (c : Char) (t : Tok) : Tok := ⟨c :: t.out, some (t.prot.getD 0 + 1), t.rest⟩
def mark (t : Tok) : Tok := ⟨t.out, some (t.prot.getD 0), t.rest⟩

/-- The scanning loop. The `Bool` is "inside single quotes". Quotes are removed, a backslash
outside quotes makes the next character literal, a backslash inside quotes is an ordinary
character, and an unquoted, unescaped terminator stops the token. -/
def scan (term : Char → Bool) : Bool → List Char → Tok
  | _, [] => ⟨[], none, []⟩
  | true, c :: cs => if c = '\'' then mark (scan term false cs) else push c (scan term true cs)
  | false, c :: cs =>
    if term c then ⟨[], none, c :: cs⟩
    else if c = '\'' then scan term true cs
    else if c = '\\' then
      match cs with
      | [] => ⟨['\\'], none, []⟩
      | d :: ds => pushProt d (scan term false ds)
    else push c (scan term false cs)

theorem scan_nil (term : Char → Bool) (b : Bool) : scan term b [] = ⟨[], none, []⟩ := by
  cases b <;> rfl

theorem scan_close (term : Char → Bool) (cs : List Char) :
    scan term true ('\'' :: cs) = mark (scan term false cs) := rfl

theorem scan_quoted (term : Char → Bool) (c : Char) (cs : List Char) (h : c ≠ '\'') :
    scan term true (c :: cs) = push c (scan term true cs) := by
  rw [scan.eq_def]; simp only [h, ite_false]

theorem scan_stop (term : Char → Bool) (c : Char) (cs : List Char) (h : term c = true) :
    scan term false (c :: cs) = ⟨[], none, c :: cs⟩ := by
  rw [scan.eq_def]; simp only [h, ite_true]

theorem scan_open (term : Char → Bool) (cs : List Char) (h : term '\'' = false) :
    scan term false ('\'' :: cs) = scan term true cs := by
  rw [scan.eq_def]; simp only [h, Bool.false_eq_true, ite_false, ite_true]

theorem scan_escape (term : Char → Bool) (d : Char) (ds : List Char) (h : term '\\' = false) :
    scan term false ('\\' :: d :: ds) = pushProt d (scan term false ds) := by
  rw [scan.eq_def]
  simp only [h, Bool.false_eq_true, ite_false, ite_true, show ('\\' : Char) ≠ '\'' by decide]

theorem scan_plain (term : Char → Bool) (c : Char) (cs : List Char) (h1 : term c = false)
    (h2 : c ≠ '\'') (h3 : c ≠ '\\') :
    scan term false (c :: cs) = push c (scan term false cs) := by
  rw [scan.eq_def]; simp only [h1, h2, h3, Bool.false_eq_true, ite_false]

def isWs (c : Char) : Bool := c = ' ' || c = '\n' || c = '\t' || c = '\r'

def rtrim (l : List Char) : List Char := (l.reverse.dropWhile isWs).reverse

/-- Trailing spaces are dropped unless quoted or escaped. -/
def Tok.text (t : Tok) : List Char :=
  t.out.take (t.prot.getD 0) ++ rtrim (t.out.drop (t.prot.getD 0))

/-- `av_get_token`: skip leading spaces, scan, trim. Returns the text and the unread input. -/
def getToken (term : Char → Bool) (s : List Char) : List Char × List Char :=
  let t := scan term false (s.dropWhile isWs)
  (t.text, t.rest)

/-- Terminators of a filter's options in a graph description. -/
def graphTerm (c : Char) : Bool := c = '[' || c = ']' || c = ',' || c = ';'
/-- Terminator of one option value. -/
def optTerm (c : Char) : Bool := c = ':'

/-! ## Closed fragments -/

/-- `seg` is read as the literal text `out` and leaves the parser where it was, whatever follows. -/
def Closed (term : Char → Bool) (seg out : List Char) : Prop :=
  ∀ rest, (scan term false (seg ++ rest)).out = out ++ (scan term false rest).out ∧
    (scan term false (seg ++ rest)).rest = (scan term false rest).rest

theorem closed_nil (term) : Closed term [] [] := fun _ => ⟨rfl, rfl⟩

theorem closed_append {term} {s1 o1 s2 o2 : List Char} (h1 : Closed term s1 o1)
    (h2 : Closed term s2 o2) : Closed term (s1 ++ s2) (o1 ++ o2) := by
  intro rest
  obtain ⟨a1, a2⟩ := h1 (s2 ++ rest)
  obtain ⟨b1, b2⟩ := h2 rest
  rw [List.append_assoc]
  exact ⟨by rw [a1, b1, List.append_assoc], by rw [a2, b2]⟩

theorem closed_char {term} {c : Char} (h1 : term c = false) (h2 : c ≠ '\'') (h3 : c ≠ '\\') :
    Closed term [c] [c] := by
  intro rest
  rw [List.singleton_append, scan_plain term c rest h1 h2 h3]
  exact ⟨rfl, rfl⟩

/-- Text without terminators, quotes or backslashes is read as itself. -/
theorem closed_plain {term} (l : List Char)
    (h : ∀ c ∈ l, term c = false ∧ c ≠ '\'' ∧ c ≠ '\\') : Closed term l l := by
  induction l with
  | nil => exact closed_nil term
  | cons c l ih =>
    obtain ⟨h1, h2, h3⟩ := h c List.mem_cons_self
    exact closed_append (closed_char h1 h2 h3) (ih fun d hd => h d (List.mem_cons_of_mem _ hd))

theorem closed_escape {term} (c : Char) (h : term '\\' = false) : Closed term ['\\', c] [c] := by
  intro rest
  rw [show ['\\', c] ++ rest = '\\' :: c :: rest from rfl, scan_escape term c rest h]
  exact ⟨rfl, rfl⟩

/-- A closed fragment stops exactly at the first terminator after it. -/
theorem closed_stop {term} {seg out : List Char} (h : Closed term seg out) (d : Char)
    (rest : List Char) (hd : term d = true) :
    (scan term false (seg ++ d :: rest)).out = out ∧
      (scan term false (seg ++ d :: rest)).rest = d :: rest := by
  obtain ⟨a, b⟩ := h (d :: rest)
  have e : scan term false (d :: rest) = ⟨[], none, d :: rest⟩ :=
    scan_stop term d rest hd
  rw [e] at a b
  exact ⟨by simpa using a, b⟩

theorem closed_end {term} {seg out : List Char} (h : Closed term seg out) :
    (scan term false seg).out = out ∧ (scan term false seg).rest = [] := by
  obtain ⟨a, b⟩ := h []
  simp only [List.append_nil] at a b
  rw [scan_nil] at a b
  exact ⟨by simpa using a, b⟩

/-! ## The two quoting functions -/

def escChar (c : Char) : List Char :=
  if c = '\\' ∨ c = ':' then ['\\', c]
  else if c = '\'' then ['\\', '\'', '\\', '\'', '\'']
  else [c]

/-- `color::filter_quote` -/
def filterQuote (v : List Char) : List Char := '\'' :: (v.flatMap escChar ++ ['\''])

/-- What the option parser should receive: `\`, `:` and `'` each behind one backslash. -/
def optEscape (v : List Char) : List Char :=
  v.flatMap fun c => if c = '\\' ∨ c = ':' ∨ c = '\'' then ['\\', c] else [c]

/-- `path.replace('\'', "'\\''")` between single quotes, as `lut3d` writes it. -/
def sdrQuote (v : List Char) : List Char :=
  '\'' :: (v.flatMap (fun c => if c = '\'' then ['\'', '\\', '\'', '\''] else [c]) ++ ['\''])

theorem filterQuote_inner (term : Char → Bool) (h1 : term '\\' = false) (h2 : term '\'' = false)
    (v rest : List Char) :
    (scan term true (v.flatMap escChar ++ '\'' :: rest)).out =
        optEscape v ++ (scan term false rest).out ∧
      (scan term true (v.flatMap escChar ++ '\'' :: rest)).rest = (scan term false rest).rest := by
  induction v with
  | nil => exact ⟨rfl, rfl⟩
  | cons c v ih =>
    obtain ⟨i1, i2⟩ := ih
    have es : optEscape (c :: v) =
        (if c = '\\' ∨ c = ':' ∨ c = '\'' then ['\\', c] else [c]) ++ optEscape v := by
      simp only [optEscape, List.flatMap_cons]
    rw [es, List.flatMap_cons, List.append_assoc]
    by_cases hb : c = '\\' ∨ c = ':'
    · have hq : c ≠ '\'' := by rcases hb with rfl | rfl <;> decide
      have hb' : c = '\\' ∨ c = ':' ∨ c = '\'' := by grind
      rw [show escChar c = ['\\', c] by simp only [escChar, hb, ite_true]]
      simp only [hb', ite_true, List.cons_append, List.nil_append]
      rw [scan_quoted term _ _ (by decide), scan_quoted term _ _ hq]
      exact ⟨by simp only [push, i1], i2⟩
    · by_cases hq : c = '\''
      · subst hq
        rw [show escChar '\'' = ['\\', '\'', '\\', '\'', '\''] by decide]
        simp only [or_true, ite_true, List.cons_append, List.nil_append]
        rw [scan_quoted term _ _ (by decide), scan_close, scan_escape term _ _ h1,
          scan_open term _ h2]
        exact ⟨by simp only [push, pushProt, mark, i1], i2⟩
      · have hb' : ¬ (c = '\\' ∨ c = ':' ∨ c = '\'') := by grind
        rw [show escChar c = [c] by simp only [escChar, hb, hq, ite_false]]
        simp only [hb', ite_false, List.cons_append, List.nil_append]
        rw [scan_quoted term _ _ hq]
        exact ⟨by simp only [push, i1], i2⟩

/-- `filter_quote` output is a closed fragment for the graph parser. -/
theorem filterQuote_closed (v : List Char) : Closed graphTerm (filterQuote v) (optEscape v) := by
  intro rest
  have h := filterQuote_inner graphTerm (by decide) (by decide) v rest
  have e : filterQuote v ++ rest = '\'' :: (v.flatMap escChar ++ '\'' :: rest) := by
    simp [filterQuote]
  rw [e, scan_open graphTerm _ (by decide)]
  exact h

/-- **No injection.** Whatever is in the value, the first delimiter the graph parser stops at is
the one speedy wrote after the closing quote. `[ ] , ;`, quotes and backslashes inside the value
never act as syntax. -/
theorem escape_no_unescaped_delim (v : List Char) (d : Char) (rest : List Char)
    (hd : graphTerm d = true) :
    (scan graphTerm false (filterQuote v ++ d :: rest)).rest = d :: rest :=
  (closed_stop (filterQuote_closed v) d rest hd).2

theorem sdrQuote_inner (v rest : List Char) :
    (scan graphTerm true
        (v.flatMap (fun c => if c = '\'' then ['\'', '\\', '\'', '\''] else [c]) ++
          '\'' :: rest)).out = v ++ (scan graphTerm false rest).out ∧
      (scan graphTerm true
        (v.flatMap (fun c => if c = '\'' then ['\'', '\\', '\'', '\''] else [c]) ++
          '\'' :: rest)).rest = (scan graphTerm false rest).rest := by
  induction v with
  | nil => exact ⟨rfl, rfl⟩
  | cons c v ih =>
    obtain ⟨i1, i2⟩ := ih
    rw [List.flatMap_cons, List.append_assoc]
    by_cases hq : c = '\''
    · subst hq
      simp only [ite_true, List.cons_append, List.nil_append]
      rw [scan_close, scan_escape graphTerm _ _ (by decide), scan_open graphTerm _ (by decide)]
      exact ⟨by simp only [pushProt, mark, i1], i2⟩
    · simp only [hq, ite_false, List.cons_append, List.nil_append]
      rw [scan_quoted graphTerm _ _ hq]
      exact ⟨by simp only [push, i1], i2⟩

/-- The Rec.709 escape is also closed at graph level, but hands the option parser the bare value. -/
theorem sdrQuote_closed (v : List Char) : Closed graphTerm (sdrQuote v) v := by
  intro rest
  have h := sdrQuote_inner v rest
  have e : sdrQuote v ++ rest = '\'' ::
      (v.flatMap (fun c => if c = '\'' then ['\'', '\\', '\'', '\''] else [c]) ++ '\'' :: rest) := by
    simp [sdrQuote]
  rw [e, scan_open graphTerm _ (by decide)]
  exact h

/-- So a LUT file name cannot add a filter on the Rec.709 route either. -/
theorem sdr_lut_no_unescaped_delim (v : List Char) (d : Char) (rest : List Char)
    (hd : graphTerm d = true) :
    (scan graphTerm false (sdrQuote v ++ d :: rest)).rest = d :: rest :=
  (closed_stop (sdrQuote_closed v) d rest hd).2

/-! ## Node count of a whole chain -/

/-- Raw texts of the filters in a linear chain, split where the graph parser splits. -/
def splitNodes : Nat → List Char → List (List Char)
  | 0, _ => []
  | n + 1, s =>
    match (scan graphTerm false s).rest with
    | ',' :: r => (scan graphTerm false s).out :: splitNodes n r
    | _ => [(scan graphTerm false s).out]

/-- `video_filters.join(",")` -/
def joinChain : List (List Char) → List Char
  | [] => []
  | [s] => s
  | s :: t :: ts => s ++ ',' :: joinChain (t :: ts)

/-- A chain of closed filters parses back to exactly those filters: none added, split or merged. -/
theorem chain_nodes_exact (fs : List (List Char × List Char)) (hne : fs ≠ [])
    (h : ∀ f ∈ fs, Closed graphTerm f.1 f.2) :
    splitNodes fs.length (joinChain (fs.map (·.1))) = fs.map (·.2) := by
  induction fs with
  | nil => exact absurd rfl hne
  | cons f fs ih =>
    have hf := h f List.mem_cons_self
    cases fs with
    | nil =>
      obtain ⟨a, b⟩ := closed_end hf
      simp [splitNodes, joinChain, a, b]
    | cons g gs =>
      have ih' := ih (by simp) (fun x hx => h x (List.mem_cons_of_mem _ hx))
      obtain ⟨a, b⟩ := closed_stop hf ',' (joinChain ((g :: gs).map (·.1))) (by decide)
      simp only [List.map_cons, List.length_cons, joinChain] at ih' a b ⊢
      rw [splitNodes]
      simp only [a, b]
      rw [ih']

/-- `lut3d=file=<quoted>` stays one filter for every file name, on both routes. -/
theorem lut_filter_is_one_node (v : List Char) :
    (∃ o, Closed graphTerm (c!"lut3d=file=" ++ filterQuote v) o) ∧
      (∃ o, Closed graphTerm (c!"lut3d=file=" ++ sdrQuote v) o) := by
  have hp : Closed graphTerm c!"lut3d=file=" c!"lut3d=file=" :=
    closed_plain _ (by decide)
  exact ⟨⟨_, closed_append hp (filterQuote_closed v)⟩, ⟨_, closed_append hp (sdrQuote_closed v)⟩⟩

/-! ## Round trip through both parsers -/

theorem optEscape_closed (v : List Char) : Closed optTerm (optEscape v) v := by
  induction v with
  | nil => exact closed_nil _
  | cons c v ih =>
    have hs : optEscape (c :: v) =
        (if c = '\\' ∨ c = ':' ∨ c = '\'' then ['\\', c] else [c]) ++ optEscape v := by
      simp [optEscape]
    rw [hs, show c :: v = [c] ++ v from rfl]
    refine closed_append ?_ ih
    split
    · exact closed_escape c (by decide)
    · rename_i hc
      refine closed_char ?_ (by grind) (by grind)
      simp only [optTerm, decide_eq_false_iff_not]; grind

/-- No space at either end. -/
def NoEdgeSpace (v : List Char) : Prop :=
  (∀ c, v.head? = some c → isWs c = false) ∧ (∀ c, v.getLast? = some c → isWs c = false)

theorem dropWhile_head {l : List Char} (h : ∀ c, l.head? = some c → isWs c = false) :
    l.dropWhile isWs = l := by
  cases l with
  | nil => rfl
  | cons c l => simp [List.dropWhile, h c rfl]

theorem rtrim_eq {l : List Char} (h : ∀ c, l.getLast? = some c → isWs c = false) :
    rtrim l = l := by
  unfold rtrim
  rw [dropWhile_head, List.reverse_reverse]
  intro c hc
  exact h c (by rwa [List.head?_reverse] at hc)

/-- Trimming does nothing to a token that does not end in a space. -/
theorem text_eq (t : Tok) (h : ∀ c, t.out.getLast? = some c → isWs c = false) : t.text = t.out := by
  unfold Tok.text
  rw [rtrim_eq, List.take_append_drop]
  intro c hc
  apply h c
  have hne : t.out.drop (t.prot.getD 0) ≠ [] := by
    intro he; rw [he] at hc; cases hc
  have hs := List.take_append_drop (t.prot.getD 0) t.out
  rw [← hs, List.getLast?_append, hc]
  rfl

theorem optEscape_head (v : List Char) (h : ∀ c, v.head? = some c → isWs c = false)
    (rest : List Char) (hr : ∀ c, rest.head? = some c → isWs c = false) :
    ∀ c, (optEscape v ++ rest).head? = some c → isWs c = false := by
  cases v with
  | nil => simpa [optEscape] using hr
  | cons a v =>
    intro c hc
    simp only [optEscape, List.flatMap_cons] at hc
    split at hc
    · simp at hc; subst hc; decide
    · simp at hc; subst hc; exact h a rfl

/-- **Round trip.** The option parser reads back exactly the value given to `filter_quote`: colons,
quotes, backslashes, commas, semicolons, brackets and inner spaces included. `rest` is what follows
the value: nothing, or `:` and further options. -/
theorem filterQuote_roundtrip (v rest : List Char) (hv : NoEdgeSpace v)
    (hr : rest = [] ∨ ∃ r, rest = ':' :: r) :
    (scan graphTerm false (filterQuote v)).out = optEscape v ∧
      getToken optTerm (optEscape v ++ rest) = (v, rest) := by
  refine ⟨(closed_end (filterQuote_closed v)).1, ?_⟩
  have hrest : ∀ c, rest.head? = some c → isWs c = false := by
    rcases hr with rfl | ⟨r, rfl⟩
    · simp
    · intro c hc; simp at hc; subst hc; decide
  unfold getToken
  rw [dropWhile_head (optEscape_head v hv.1 rest hrest)]
  have key : (scan optTerm false (optEscape v ++ rest)).out = v ∧
      (scan optTerm false (optEscape v ++ rest)).rest = rest := by
    rcases hr with rfl | ⟨r, rfl⟩
    · simpa using closed_end (optEscape_closed v)
    · exact closed_stop (optEscape_closed v) ':' r (by decide)
  simp only [key.2]
  rw [text_eq _ (by rw [key.1]; exact hv.2), key.1]

/-- The one gap in `filter_quote`: spaces at the ends of a value are trimmed by the option parser,
because the graph parser has already consumed the quotes that protected them. -/
theorem filterQuote_edge_space_lost :
    getToken optTerm (optEscape c!" look.cube") = (c!"look.cube", []) := by decide

/-! ## Where the Rec.709 escape fails -/

/-- A `:` in the file name always cuts it short: the option parser sees only the part before, and
the rest becomes further options. -/
theorem sdr_colon_truncates (a b : List Char)
    (h : ∀ c ∈ a, c ≠ ':' ∧ c ≠ '\'' ∧ c ≠ '\\') :
    (scan graphTerm false (sdrQuote (a ++ ':' :: b))).out = a ++ ':' :: b ∧
      (scan optTerm false (a ++ ':' :: b)).out = a ∧
      (scan optTerm false (a ++ ':' :: b)).rest = ':' :: b := by
  have hc : Closed optTerm a a := closed_plain a fun c hc => by
    obtain ⟨h1, h2, h3⟩ := h c hc
    exact ⟨by simp [optTerm, h1], h2, h3⟩
  exact ⟨(closed_end (sdrQuote_closed _)).1, closed_stop hc ':' b (by decide)⟩

/-- `--lut 'id.cube:interp=nearest'` loads `id.cube` and sets an option. -/
theorem sdr_option_injection :
    getToken optTerm (scan graphTerm false (sdrQuote c!"id.cube:interp=nearest")).out =
      (c!"id.cube", c!":interp=nearest") := by decide

/-- `it's.cube` is looked up as `its.cube`. -/
theorem sdr_quote_lost :
    getToken optTerm (scan graphTerm false (sdrQuote c!"it's.cube")).out =
      (c!"its.cube", []) := by decide

/-- `a\b.cube` is looked up as `ab.cube`. -/
theorem sdr_backslash_lost :
    getToken optTerm (scan graphTerm false (sdrQuote c!"a\\b.cube")).out =
      (c!"ab.cube", []) := by decide

/-- The same three names survive `filter_quote`, so the fix is to call it from `lut3d`. -/
theorem filterQuote_fixes_sdr_cases :
    ∀ v ∈ [c!"id.cube:interp=nearest", c!"it's.cube", c!"a\\b.cube"],
      getToken optTerm (scan graphTerm false (filterQuote v)).out = (v, []) := by decide

/-! ## Raw passthrough: `--curves` and `--selective-color` -/

/-- An unquoted value with a top-level comma becomes two filters, whatever the two halves are. -/
theorem raw_value_injects_filter (pre a b a' b' : List Char) (hp : Closed graphTerm pre pre)
    (ha : Closed graphTerm a a') (hb : Closed graphTerm b b') :
    splitNodes 2 (pre ++ (a ++ ',' :: b)) = [pre ++ a', b'] := by
  have h := chain_nodes_exact [(pre ++ a, pre ++ a'), (b, b')] (by simp) (by
    intro f hf
    simp only [List.mem_cons, List.not_mem_nil, or_false] at hf
    rcases hf with rfl | rfl
    · exact closed_append hp ha
    · exact hb)
  simpa [joinChain] using h

/-- `--curves 'preset=lighter,hflip'` also flips the picture. -/
theorem curves_injects_hflip :
    splitNodes 2 c!"curves=preset=lighter,hflip" =
      [c!"curves=preset=lighter", c!"hflip"] := by decide

/-- All `:`-separated options of one filter. -/
def splitOpts : Nat → List Char → List (List Char)
  | 0, _ => []
  | n + 1, s =>
    match getToken optTerm s with
    | (t, ':' :: r) => t :: splitOpts n r
    | (t, _) => [t]

/-- The `--selective-color` example in the README and in `--help` is read as two filters, the
second one called `blues`. -/
theorem readme_selective_color_is_two_filters :
    splitNodes 2 c!"selectivecolor=reds=0.1:0:-0.1:0,blues=-0.1:0:0.1:0" =
      [c!"selectivecolor=reds=0.1:0:-0.1:0", c!"blues=-0.1:0:0.1:0"] := by decide

/-- The `portrait` preset's value is read as `reds=0` followed by three options with no name, which
FFmpeg rejects. The preset therefore always fails. -/
theorem portrait_preset_options :
    splitOpts 4 c!"reds=0:-0.05:0.05:0" =
      [c!"reds=0", c!"-0.05", c!"0.05", c!"0"] := by decide

end Speedy.Filter

/-! ## Output path against input paths -/

namespace Speedy.Paths

abbrev Path := List String
abbrev Bytes := List UInt8

/-- A file system as FFmpeg sees it: `resolve` follows `..`, symlinks and hard links to a file
identity (device and inode), `data` is what that file holds. -/
structure FS where
  resolve : Path → Option Nat
  data : Nat → Bytes

def FS.read (fs : FS) (p : Path) : Option Bytes := (fs.resolve p).map fs.data

/-- Opening `out` for writing and storing `new`: truncates the existing file, whatever name it was
reached by, or creates one with the unused identity `fresh`. -/
def FS.write (fs : FS) (fresh : Nat) (out : Path) (new : Bytes) : FS :=
  match fs.resolve out with
  | some i => ⟨fs.resolve, fun j => if j = i then new else fs.data j⟩
  | none => ⟨fun p => if p = out then some fresh else fs.resolve p,
             fun j => if j = fresh then new else fs.data j⟩

/-- What an input reads after the write, in all cases. -/
theorem read_after_write (fs : FS) (fresh : Nat) (out p : Path) (new : Bytes) (i : Nat)
    (hp : fs.resolve p = some i) (hf : ∀ q, fs.resolve q ≠ some fresh) :
    (fs.write fresh out new).read p =
      if fs.resolve out = some i then some new else fs.read p := by
  unfold FS.write FS.read
  cases ho : fs.resolve out with
  | some j =>
    by_cases hij : i = j
    · subst hij; simp [hp]
    · have : ¬ j = i := fun h => hij h.symm
      simp [hp, hij, this]
  | none =>
    have hpo : p ≠ out := by intro h; rw [h, ho] at hp; cases hp
    have hif : i ≠ fresh := by intro h; exact hf p (by rw [hp, h])
    simp [hp, hpo, hif]

/-! ### The guard speedy should have -/

/-- Refuse when the output is the same file as an input, by identity rather than by name. -/
def sameFileGuard (fs : FS) (inputs : List Path) (out : Path) : Bool :=
  inputs.all fun p => (fs.resolve p).isNone || fs.resolve out != fs.resolve p

/-- With that guard, writing the output changes no input, through any combination of `..`,
symlinks and hard links. The base commit had no such check; `FixedPaths.lean` proves the one that
was added. -/
theorem output_never_overwrites_input (fs : FS) (fresh : Nat) (inputs : List Path) (out : Path)
    (new : Bytes) (hf : ∀ q, fs.resolve q ≠ some fresh)
    (hg : sameFileGuard fs inputs out = true) :
    ∀ p ∈ inputs, ∀ i, fs.resolve p = some i →
      (fs.write fresh out new).read p = fs.read p := by
  intro p hp i hi
  rw [read_after_write fs fresh out p new i hi hf]
  have h := List.all_eq_true.mp hg p hp
  rw [hi] at h
  have hne : fs.resolve out ≠ some i := by
    intro he; rw [he] at h; simp at h
  simp [hne]

/-- The guard is also not stricter than needed: when it refuses, some input would be replaced. -/
theorem guard_refusal_is_justified (fs : FS) (fresh : Nat) (inputs : List Path) (out : Path)
    (new : Bytes) (hf : ∀ q, fs.resolve q ≠ some fresh)
    (hg : sameFileGuard fs inputs out = false) :
    ∃ p ∈ inputs, (fs.write fresh out new).read p = some new := by
  obtain ⟨p, hp, h⟩ := List.all_eq_false.mp hg
  refine ⟨p, hp, ?_⟩
  cases hi : fs.resolve p with
  | none => simp [hi] at h
  | some i =>
    rw [read_after_write fs fresh out p new i hi hf]
    have : fs.resolve out = some i := by rw [hi] at h; simpa using h
    simp [this]

/-! ### What runs today -/

/-- FFmpeg's own check: refuse only if the output string equals an input string. -/
def ffmpegRefuses (cmdInputs : List Path) (out : Path) : Bool := cmdInputs.contains out

/-- The inputs of the command that writes the user's output. The plain route passes the user's
clips; the stabilised route passes an intermediate from the temp directory
(`video_processor.rs:977-984`, `:1037-1040`). -/
def finalInputs (stabilize : Bool) (inputs : List Path) (graded : Path) : List Path :=
  if stabilize then [graded] else inputs

/-- speedy as written: always `-y`, no check of its own. -/
def rustRun (fs : FS) (fresh : Nat) (stabilize : Bool) (inputs : List Path) (graded out : Path)
    (new : Bytes) : FS :=
  if ffmpegRefuses (finalInputs stabilize inputs graded) out then fs else fs.write fresh out new

/-- Without stabilisation, giving the identical path is safe, thanks to FFmpeg. -/
theorem rust_identical_path_refused (fs : FS) (fresh : Nat) (inputs : List Path)
    (graded out : Path) (new : Bytes) (h : out ∈ inputs) :
    rustRun fs fresh false inputs graded out new = fs := by
  have : ffmpegRefuses (finalInputs false inputs graded) out = true := by
    simpa [ffmpegRefuses, finalInputs] using h
  simp [rustRun, this]

/-- Discrepancy: any other name for the same file gets through and the source is replaced. -/
theorem rust_alias_destroys_input (fs : FS) (fresh : Nat) (inputs : List Path)
    (graded out p : Path) (new : Bytes) (i : Nat) (hf : ∀ q, fs.resolve q ≠ some fresh)
    (hout : out ∉ inputs) (hi : fs.resolve p = some i) (ho : fs.resolve out = some i) :
    (rustRun fs fresh false inputs graded out new).read p = some new := by
  have : ffmpegRefuses (finalInputs false inputs graded) out = false := by
    simpa [ffmpegRefuses, finalInputs] using hout
  simp only [rustRun, this]
  rw [show (if false = true then fs else fs.write fresh out new) = fs.write fresh out new from rfl,
    read_after_write fs fresh out p new i hi hf]
  simp [ho]

/-- Discrepancy: with stabilisation even `-i a.mp4 -o a.mp4` replaces the source, because FFmpeg
only ever compares the output with the intermediate. -/
theorem rust_stabilize_in_place_destroys_input (fs : FS) (fresh : Nat) (inputs : List Path)
    (graded p : Path) (new : Bytes) (i : Nat) (hf : ∀ q, fs.resolve q ≠ some fresh)
    (hi : fs.resolve p = some i) (hg : p ≠ graded) :
    (rustRun fs fresh true inputs graded p new).read p = some new := by
  have : ffmpegRefuses (finalInputs true inputs graded) p = false := by
    simp [ffmpegRefuses, finalInputs, hg]
  simp only [rustRun, this]
  rw [show (if false = true then fs else fs.write fresh p new) = fs.write fresh p new from rfl,
    read_after_write fs fresh p p new i hi hf]
  simp [hi]

/-- `std::path::absolute` on Unix: prefix the working directory, drop `.`, keep `..`. -/
def absolutize (cwd p : Path) : Path :=
  (if p.head? = some "/" then p else cwd ++ p).filter (· ≠ ".")

/-- So `./a.mp4` is recognised as `a.mp4`, but `sub/../a.mp4` is not. -/
theorem absolutize_keeps_dotdot :
    absolutize ["/", "v"] [".", "a.mp4"] = absolutize ["/", "v"] ["a.mp4"] ∧
      absolutize ["/", "v"] ["sub", "..", "a.mp4"] ≠ absolutize ["/", "v"] ["a.mp4"] := by decide

/-- An absolute output path can never be read as an FFmpeg option, even for `-o -y.mp4`. -/
theorem absolute_path_is_not_an_option (cwd p : Path) (h : cwd.head? = some "/") :
    (absolutize cwd p).head? = some "/" := by
  unfold absolutize
  split
  · rename_i hp
    cases p with
    | nil => simp at hp
    | cons a p => simp at hp; subst hp; simp
  · cases cwd with
    | nil => simp at h
    | cons a cwd => simp at h; subst h; simp

end Speedy.Paths
