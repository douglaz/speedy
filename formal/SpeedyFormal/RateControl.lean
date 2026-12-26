/-!
# `--bitrate` against `-crf` (S2)

Models, at `5630049`, the encoder options that `FFmpegCommand::build` writes between `-map` and the
output name (`speedy-core/src/ffmpeg_wrapper.rs:578-633`), as `VideoProcessor::plan`
(`video_processor.rs:655-679`) and `stabilize::transform` (`stabilize.rs:178-192`) fill them in.
Both always call `quality(effective_quality())` and add `bitrate(..)` when one is set.

What an encoder does with the options is `effect`. It is a hand-written table of what FFmpeg 9.0.2
was measured to do; see `AUDIT_VS_RUST.md`.

The section "Target" is a requirement for the v2 pass. It describes no existing Rust code.
-/

namespace Speedy.Rate

/-- An option and its value. -/
abbrev Opt := String × String

/-! ## The argument builder -/

/-- The parts of a command that have nothing to do with rate control. -/
structure Enc where
  codec : String
  pixFmt : String
  audioCodec : Option String
  preset : Option String
  threads : Option Nat
  /-- `preserve_metadata` was called (it is not for stabilisation passes). -/
  keepMeta : Bool
  /-- The output is MP4, MOV or M4V. -/
  mp4 : Bool
  hdr : Bool

def opt (flag : String) : Option String → List Opt
  | none => []
  | some v => [(flag, v)]

def headOpts (e : Enc) : List Opt :=
  [("-c:v", e.codec), ("-pix_fmt", e.pixFmt)] ++
    ((if e.codec = "libx265" then [("-flags", "+cgop")] else []) ++ opt "-c:a" e.audioCodec)

/-- `color::hlg_output_args`. -/
def hlgOpts : List Opt :=
  [("-color_primaries", "bt2020"), ("-color_trc", "arib-std-b67"), ("-colorspace", "bt2020nc"),
    ("-color_range", "tv"),
    ("-x265-params", "colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc:range=limited")]

def tailOpts (e : Enc) : List Opt :=
  opt "-preset" e.preset ++ (opt "-threads" (e.threads.map toString) ++
    ((if e.keepMeta then [("-map_metadata", "0")] else []) ++
      ((if e.keepMeta && e.mp4 then [("-movflags", "use_metadata_tags")] else []) ++
        (if e.hdr then hlgOpts else []))))

/-- The option list, with the rate-control options at the place the builder writes them. -/
def encoderOpts (e : Enc) (rate : List Opt) : List Opt := headOpts e ++ (rate ++ tailOpts e)

/-- Options that choose a rate-control mode, including ones speedy does not use today. -/
def rateFlags : List String :=
  ["-crf", "-b:v", "-q:v", "-qscale:v", "-qp", "-cq", "-global_quality"]

def active (l : List Opt) : List Opt := l.filter fun o => rateFlags.contains o.1

theorem active_opt {flag : String} (h : rateFlags.contains flag = false) (v : Option String) :
    active (opt flag v) = [] := by
  cases v with
  | none => rfl
  | some v => simp only [active, opt, List.filter, h]

theorem active_append (a b : List Opt) : active (a ++ b) = active a ++ active b :=
  List.filter_append ..

theorem active_ite {l : List Opt} (h : active l = []) (c : Prop) [Decidable c] :
    active (if c then l else []) = [] := by split <;> first | exact h | rfl

theorem active_head (e : Enc) : active (headOpts e) = [] := by
  unfold headOpts
  rw [active_append, active_append, active_ite (by decide), active_opt (by decide)]
  simp only [active, List.filter]
  rfl

theorem active_tail (e : Enc) : active (tailOpts e) = [] := by
  unfold tailOpts
  simp only [active_append, active_opt (show rateFlags.contains "-preset" = false by decide),
    active_opt (show rateFlags.contains "-threads" = false by decide),
    active_ite (show active [("-map_metadata", "0")] = [] by decide),
    active_ite (show active [("-movflags", "use_metadata_tags")] = [] by decide),
    active_ite (show active hlgOpts = [] by decide), List.append_nil]

/-- No other option selects a rate-control mode. -/
theorem active_encoderOpts (e : Enc) (rate : List Opt) :
    active (encoderOpts e rate) = active rate := by
  simp only [encoderOpts, active_append, active_head, active_tail, List.nil_append, List.append_nil]

def crfOpt (q : Nat) : Opt := ("-crf", toString q)
def bitrateOpt (mbps : Nat) : Opt := ("-b:v", toString mbps ++ "M")

/-! ## What encoders do with it -/

inductive Family
  /-- libx264, libx265: `-crf` wins and `-b:v` is ignored. -/
  | crfWins
  /-- libvpx-vp9, libaom-av1: with both, the bitrate limits the constant-quality mode. -/
  | capped
  /-- prores_ks: neither has an effect. -/
  | neither
  deriving DecidableEq

/-- `none`: an encoder this file says nothing about, such as the hardware ones. -/
def family (codec : String) : Option Family :=
  if codec = "libx264" ∨ codec = "libx265" then some .crfWins
  else if codec = "libvpx-vp9" ∨ codec = "libaom-av1" then some .capped
  else if codec = "prores_ks" then some .neither
  else none

inductive Effect
  | constantQuality (q : String)
  | averageBitrate (b : String)
  | cappedQuality (q b : String)
  | encoderDefault
  deriving DecidableEq

def value (l : List Opt) (flag : String) : Option String :=
  ((active l).find? fun o => o.1 == flag).map (·.2)

def effect (f : Family) (l : List Opt) : Effect :=
  match f, value l "-crf", value l "-b:v" with
  | .neither, _, _ => .encoderDefault
  | _, none, none => .encoderDefault
  | _, some q, none => .constantQuality q
  | _, none, some b => .averageBitrate b
  | .crfWins, some q, some _ => .constantQuality q
  | .capped, some q, some b => .cappedQuality q b

/-! ## The code at `5630049` -/

/-- `quality` is `effective_quality()`, which is always a number. -/
def rustRate (quality : Nat) (bitrate : Option Nat) : List Opt :=
  crfOpt quality :: (bitrate.map bitrateOpt).toList

def rustOpts (e : Enc) (quality bitrate : Option Nat) : List Opt :=
  encoderOpts e (rustRate (quality.getD (if e.hdr then 18 else 23)) bitrate)

theorem active_rustOpts (e : Enc) (quality bitrate : Option Nat) :
    active (rustOpts e quality bitrate) =
      rustRate (quality.getD (if e.hdr then 18 else 23)) bitrate := by
  unfold rustOpts
  rw [active_encoderOpts]
  cases bitrate <;> rfl

/-- **S2.** At `5630049` every run with a bitrate writes both `-crf` and `-b:v`, on every route and
for every codec, whether or not `--quality` was given. -/
theorem rust_bitrate_always_emits_both (e : Enc) (quality : Option Nat) (b : Nat) :
    active (rustOpts e quality (some b)) =
      [crfOpt (quality.getD (if e.hdr then 18 else 23)), bitrateOpt b] :=
  active_rustOpts e quality (some b)

/-- With libx264 and libx265, the defaults, `--bitrate` changes nothing at all: any value gives the
same encode as leaving it out. -/
theorem rust_bitrate_is_ignored (e : Enc) (quality : Option Nat) (b : Nat) :
    effect .crfWins (rustOpts e quality (some b)) = effect .crfWins (rustOpts e quality none) := by
  unfold effect value
  rw [active_rustOpts, active_rustOpts]
  rfl

/-- No encoder in the modelled table (`family`) is ever asked for a plain average bitrate, whatever
the user passes. `VideoProcessor::codec` (`video_processor.rs:167-180`) passes any name it does not
know straight through, hardware encoders such as `h264_nvenc` included. Those were not measured, and
this says nothing about them. -/
theorem rust_never_average_bitrate (f : Family) (e : Enc) (quality bitrate : Option Nat)
    (v : String) :
    effect f (rustOpts e quality bitrate) ≠ .averageBitrate v := by
  unfold effect value
  rw [active_rustOpts]
  cases f <;> cases bitrate <;> simp [rustRate, crfOpt, bitrateOpt]

/-- Hardware encoders are outside the table, so no theorem about `effect` reaches them. -/
theorem hardware_encoders_are_unmeasured :
    ["h264_nvenc", "hevc_nvenc", "hevc_vaapi", "h264_videotoolbox"].map family =
      [none, none, none, none] := by decide

/-- `--bitrate 40` with nothing else. -/
theorem rust_bitrate_40_gives_crf_23 :
    let e : Enc := ⟨"libx264", "yuv420p", none, none, none, true, true, false⟩
    active (rustOpts e none (some 40)) = [("-crf", "23"), ("-b:v", "40M")] ∧
      effect .crfWins (rustOpts e none (some 40)) = .constantQuality "23" := by decide

/-! ## Target for v2: one mode -/

inductive Mode
  | crf (q : Nat)
  | bitrate (mbps : Nat)
  deriving DecidableEq

def Mode.opt : Mode → Opt
  | .crf q => crfOpt q
  | .bitrate b => bitrateOpt b

/-- Flags given on the command line, not clap defaults. -/
structure Request where
  quality : Option Nat
  bitrate : Option Nat

/-- One mode per run: an explicit flag, else the preset's mode, else the default CRF. Both flags at
once are refused. A preset has one mode, not a quality and a bitrate. -/
def choose (r : Request) (preset : Option Mode) (hdr : Bool) : Option Mode :=
  match r.quality, r.bitrate with
  | some _, some _ => none
  | some q, none => some (.crf q)
  | none, some b => some (.bitrate b)
  | none, none => some (preset.getD (.crf (if hdr then 18 else 23)))

/-- Whether the mode is sent to the encoder. In the table, that is whether the encoder acts on it.
`-b:v 0M` counts as no bitrate at all. An encoder that is not in the table gets no `-crf`, but does
get `-b:v`, unmeasured. -/
def takes (codec : String) : Mode → Bool
  | .crf _ => family codec == some .crfWins || family codec == some .capped
  | .bitrate b => b != 0 && family codec != some .neither && codec != "copy"

/-- The rate options of a pass, or `none` when the run must be refused: a flag the user gave is
honoured or refused, while a default the encoder has no use for is left out. -/
def v2Rate (codec : String) (r : Request) (preset : Option Mode) (hdr : Bool) : Option (List Opt) :=
  match choose r preset hdr with
  | none => none
  | some m =>
    if takes codec m then some [m.opt]
    else if r.quality.isSome || r.bitrate.isSome then none
    else some []

theorem active_mode (m : Mode) : active [m.opt] = [m.opt] := by cases m <;> rfl

/-- The three shapes a v2 option list can have. -/
inductive OneMode (l : List Opt) : Prop
  | none (h : active l = [])
  | crf (q : Nat) (h : active l = [crfOpt q])
  | bitrate (b : Nat) (h : active l = [bitrateOpt b])

/-- **S2, target.** Every accepted command has at most one rate-control option: `-crf`, or `-b:v`,
or neither. -/
theorem v2_at_most_one_rate_mode {e : Enc} {r : Request} {preset : Option Mode} {rate : List Opt}
    (h : v2Rate e.codec r preset e.hdr = some rate) :
    OneMode (encoderOpts e rate) ∧ (active (encoderOpts e rate)).length ≤ 1 := by
  rw [active_encoderOpts]
  unfold v2Rate at h
  split at h
  · cases h
  next m _ =>
    split at h
    · cases h
      refine ⟨?_, by simp [active_mode]⟩
      cases m with
      | crf q => exact .crf q (by rw [active_encoderOpts]; exact active_mode _)
      | bitrate b => exact .bitrate b (by rw [active_encoderOpts]; exact active_mode _)
    · split at h
      · cases h
      · cases h
        exact ⟨.none (by rw [active_encoderOpts]; rfl), by simp [active]⟩

/-- The mode is the one the user asked for: `--bitrate b` gives `-b:v b` alone and `--quality q`
gives `-crf q` alone, over any preset. -/
theorem v2_rate_matches_request {e : Enc} {r : Request} {preset : Option Mode} {rate : List Opt}
    (h : v2Rate e.codec r preset e.hdr = some rate) :
    (∀ b, r.bitrate = some b → active (encoderOpts e rate) = [bitrateOpt b]) ∧
      ∀ q, r.quality = some q → active (encoderOpts e rate) = [crfOpt q] := by
  obtain ⟨rq, rb⟩ := r
  rw [active_encoderOpts]
  cases rq <;> cases rb <;> simp only [v2Rate, choose, Option.isSome, Bool.or_true, Bool.true_or,
    ite_true, reduceCtorEq] at h
  · exact ⟨fun _ h => (nomatch h), fun _ h => (nomatch h)⟩
  · split at h
    · cases h
      exact ⟨fun b hb => (by cases hb; rfl), fun _ h => (nomatch h)⟩
    · cases h
  · split at h
    · cases h
      exact ⟨fun _ h => (nomatch h), fun q hq => (by cases hq; rfl)⟩
    · cases h

/-- And an encoder in the modelled table (`hf`) acts on it: `--bitrate` really gives an average
bitrate, `--quality` a constant quality. For any other encoder `takes` refuses `--quality` and
passes `--bitrate` on, with an effect that was not measured. -/
theorem v2_encoder_obeys_request {e : Enc} {r : Request} {preset : Option Mode} {rate : List Opt}
    {f : Family} (hf : family e.codec = some f) (h : v2Rate e.codec r preset e.hdr = some rate) :
    (∀ b, r.bitrate = some b →
      effect f (encoderOpts e rate) = .averageBitrate (toString b ++ "M")) ∧
      ∀ q, r.quality = some q → effect f (encoderOpts e rate) = .constantQuality (toString q) := by
  have hm := v2_rate_matches_request h
  have hx : ∀ m : Mode, choose r preset e.hdr = some m →
      r.quality.isSome || r.bitrate.isSome → takes e.codec m = true := by
    intro m hc hs
    unfold v2Rate at h
    simp only [hc, hs, ite_true] at h
    split at h
    · assumption
    · cases h
  have hne : ∀ b, takes e.codec (.bitrate b) = true → f ≠ .neither := by
    intro b ht he; simp [takes, hf, he] at ht
  have hne' : ∀ q, takes e.codec (.crf q) = true → f ≠ .neither := by
    intro q ht he; simp [takes, hf, he] at ht
  constructor
  · intro b hb
    have hq : r.quality = none := by
      cases hq : r.quality with
      | none => rfl
      | some q => simp [v2Rate, choose, hq, hb] at h
    have := hne b (hx _ (by simp [choose, hq, hb]) (by simp [hb]))
    unfold effect value
    rw [hm.1 b hb]
    cases f <;> first | rfl | contradiction
  · intro q hq
    have hb : r.bitrate = none := by
      cases hb : r.bitrate with
      | none => rfl
      | some b => simp [v2Rate, choose, hq, hb] at h
    have := hne' q (hx _ (by simp [choose, hq, hb]) (by simp [hq]))
    unfold effect value
    rw [hm.2 q hq]
    cases f <;> first | rfl | contradiction

/-- What is refused: both flags at once, or a flag that `takes` rules out for the encoder. Nothing
else. -/
theorem v2_refusal_iff (codec : String) (r : Request) (preset : Option Mode) (hdr : Bool) :
    v2Rate codec r preset hdr = none ↔
      (r.quality.isSome ∧ r.bitrate.isSome) ∨
      (∃ q, r.quality = some q ∧ takes codec (.crf q) = false) ∨
      ∃ b, r.bitrate = some b ∧ takes codec (.bitrate b) = false := by
  obtain ⟨rq, rb⟩ := r
  cases rq <;> cases rb <;> simp [v2Rate, choose]
  generalize preset.getD _ = m
  cases takes codec m <;> simp

/-! ### Stabilisation -/

/-- The graded intermediate is always a CRF encode, at 16 or better. There is no quality to take the
minimum with when a bitrate was asked for. -/
def v2Intermediate (codec : String) (m : Mode) : List Opt :=
  let q := match m with
    | .crf q => min q 16
    | .bitrate _ => 16
  if takes codec (.crf q) then [crfOpt q] else []

/-- Every pass of a stabilised stitch: the intermediate never carries the bitrate, the transform has
the chosen mode, and the joining pass (`-c copy`) has none. -/
theorem v2_every_stabilised_pass_has_one_mode {e copy : Enc} {r : Request} {preset : Option Mode}
    {rate : List Opt} {m : Mode} (h : v2Rate e.codec r preset e.hdr = some rate) :
    ∀ pass ∈ [encoderOpts e (v2Intermediate e.codec m), encoderOpts e rate, encoderOpts copy []],
      (active pass).length ≤ 1 := by
  intro pass hp
  simp only [List.mem_cons, List.not_mem_nil, or_false] at hp
  rcases hp with rfl | rfl | rfl
  · rw [active_encoderOpts]
    unfold v2Intermediate
    dsimp only
    generalize (match m with | .crf q => min q 16 | .bitrate _ => 16) = q
    split
    · exact Nat.le_refl 1
    · exact Nat.zero_le 1
  · exact (v2_at_most_one_rate_mode h).2
  · rw [active_encoderOpts]; exact Nat.zero_le 1

/-! ### A fix in the builder alone is not enough -/

/-- "If a bitrate is set, leave out `-crf`", applied to the two fields the processor has today. -/
def builderOnlyFix (quality : Nat) : Option Nat → List Opt
  | some b => [bitrateOpt b]
  | none => [crfOpt quality]

/-- `--preset youtube --quality 20`: the preset's 16 Mbps is still in its field, so the user's
explicit quality is dropped. By the time the builder runs, nobody knows which one was asked for. -/
theorem builder_only_fix_drops_explicit_quality :
    active (builderOnlyFix 20 (some 16)) = [bitrateOpt 16] ∧
      v2Rate "libx264" ⟨some 20, none⟩ (some (.bitrate 16)) false = some [crfOpt 20] := by decide

end Speedy.Rate
