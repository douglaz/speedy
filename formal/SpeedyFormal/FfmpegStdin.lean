/-!
# FFmpeg and the caller's standard input (S1)

While it encodes, FFmpeg polls standard input for single-letter commands, whether or not it is a
terminal. `q` ends the encode early: the file is finalised, is valid, and the exit status is 0.

Models, at `5630049`:

* `FFmpegCommand::execute` (`speedy-core/src/ffmpeg_wrapper.rs:636-652`, `spawn`), and
  `stabilize::detect` and `stabilize::concat` (`speedy-core/src/stabilize.rs:124-135`, `:236-255`,
  `status`). None of them sets `stdin`, and `spawn` and `status` inherit it;
* the frame-count check and retries of `stabilize::transform` (`stabilize.rs:177-197`).

The section "Target" is a requirement for the v2 pass (`.stdin(Stdio::null())`). It describes no
existing Rust code.
-/

namespace Speedy.Stdin

variable {α : Type}

/-! ## One FFmpeg run -/

/-- How a run ended: exit status, frames in the finished file, bytes left on its standard input. -/
structure Exit (α : Type) where
  code : Nat
  out : List α
  left : List Char
  deriving DecidableEq

def Exit.push (f : α) (r : Exit α) : Exit α := { r with out := f :: r.out }

/-- What a run cannot control. `poll t`: a keyboard poll happens before frame `t` (FFmpeg polls
about every 100 ms, so which frames depends on timing). `fault t`: the run is killed or fails before
frame `t`, with a nonzero status (`some c` is status `c + 1`). -/
structure Timing where
  poll : Nat → Bool
  fault : Nat → Option Nat

/-- The transcode loop from frame `t` on. A poll takes one byte; at end of input it finds nothing.
Only `q` acts here. Real FFmpeg also reads `c` and `C`, which change filter options, so the model
understates what a stray byte can do. -/
def encodeFrom (x : Timing) : Nat → List Char → List α → Exit α
  | t, inp, [] =>
    match x.fault t with
    | some c => ⟨c + 1, [], inp⟩
    | none => ⟨0, [], inp⟩
  | t, inp, f :: fs =>
    match x.fault t with
    | some c => ⟨c + 1, [], inp⟩
    | none =>
      if x.poll t then
        match inp with
        | [] => (encodeFrom x (t + 1) [] fs).push f
        | c :: rest => if c = 'q' then ⟨0, [], rest⟩ else (encodeFrom x (t + 1) rest fs).push f
      else (encodeFrom x (t + 1) inp fs).push f

inductive Wiring
  | inherit
  | null
  deriving DecidableEq

/-- What the child finds on its standard input when speedy's own holds `ext`. -/
def childStdin : Wiring → List Char → List Char
  | .inherit, ext => ext
  | .null, _ => []

/-- What is left for speedy's caller, for example the `while read` loop that started it. -/
def callerLeft : Wiring → List Char → Exit α → List Char
  | .inherit, _, r => r.left
  | .null, ext, _ => ext

def ffmpeg (w : Wiring) (ext : List Char) (x : Timing) (src : List α) : Exit α :=
  encodeFrom x 0 (childStdin w ext) src

/-! ## The code at `5630049` -/

/-- Frames are only ever lost silently because of a `q`. -/
theorem encodeFrom_complete (x : Timing) (src : List α) : ∀ (t : Nat) (inp : List Char),
    'q' ∉ inp → (encodeFrom x t inp src).code = 0 → (encodeFrom x t inp src).out = src := by
  induction src with
  | nil => intro t inp _ h; unfold encodeFrom at h ⊢; split <;> simp_all
  | cons f fs ih =>
    intro t inp hq h
    unfold encodeFrom at h ⊢
    cases hx : x.fault t with
    | some c => simp [hx] at h
    | none =>
      simp only [hx] at h ⊢
      cases hp : x.poll t with
      | false =>
        simp only [hp, Bool.false_eq_true, ite_false, Exit.push] at h ⊢
        rw [ih _ _ hq h]
      | true =>
        simp only [hp, ite_true] at h ⊢
        cases inp with
        | nil => simp only [Exit.push] at h ⊢; rw [ih _ _ hq h]
        | cons c rest =>
          simp only [List.mem_cons, not_or] at hq
          simp only [ite_eq_right (Ne.symm hq.1), Exit.push] at h ⊢
          rw [ih _ _ hq.2 h]

theorem encodeFrom_quits (src : List α) (rest : List Char) : ∀ (t k : Nat), k < src.length →
    encodeFrom ⟨fun s => s == t + k, fun _ => none⟩ t ('q' :: rest) src =
      ⟨0, src.take k, rest⟩ := by
  induction src with
  | nil => intro t k h; cases h
  | cons f fs ih =>
    intro t k h
    unfold encodeFrom
    cases k with
    | zero => simp
    | succ k =>
      have e : t + (k + 1) = t + 1 + k := by omega
      have ne : (t == t + (k + 1)) = false := by simp
      simp only [ne, Bool.false_eq_true, ite_false]
      rw [e, ih (t + 1) k (by simpa using h)]
      rfl

/-- **S1.** At `5630049` one inherited `q` can cut the output at any frame, and the run still
reports success. -/
theorem rust_stdin_q_truncates_silently (src : List α) (k : Nat) (h : k < src.length) :
    ∃ x : Timing, (ffmpeg .inherit ['q'] x src).code = 0 ∧
      (ffmpeg .inherit ['q'] x src).out = src.take k ∧
      (ffmpeg .inherit ['q'] x src).out ≠ src := by
  have e := encodeFrom_quits src [] 0 k h
  refine ⟨_, congrArg Exit.code e, congrArg Exit.out e, fun hs => ?_⟩
  have := congrArg List.length ((congrArg Exit.out e).symm.trans hs)
  simp only [List.length_take] at this
  omega

/-- A silent truncation always comes from a `q` on speedy's own standard input. -/
theorem rust_silent_truncation_needs_q {ext : List Char} {x : Timing} {src : List α}
    (h0 : (ffmpeg .inherit ext x src).code = 0) (h : (ffmpeg .inherit ext x src).out ≠ src) :
    'q' ∈ ext :=
  Classical.byContradiction fun hq => h (encodeFrom_complete x src 0 ext hq h0)

/-- `while read f; do speedy -i "$f" ...; done < list`: no terminal and no key press. FFmpeg eats
the rest of the list and stops at the `q` of a file name. The clip has 6 of its 10 frames, the
status is 0, and the loop goes on with the mangled name `.mov`. -/
theorem rust_file_list_on_stdin_truncates :
    ffmpeg .inherit "b.mov\nq.mov\n".toList ⟨fun _ => true, fun _ => none⟩ (List.range 10) =
      ⟨0, [0, 1, 2, 3, 4, 5], ".mov\n".toList⟩ := by decide

/-! ### Which launches are affected -/

inductive Launch
  | spawn
  | status
  | output
  deriving DecidableEq

/-- `std::process::Command` when `stdin` was not called: `output` does not inherit it, the others
do. -/
def Launch.default : Launch → Wiring
  | .spawn => .inherit
  | .status => .inherit
  | .output => .null

/-- Every process speedy starts outside its tests. -/
def rustSites : List (String × Launch) :=
  [("ffmpeg_wrapper::execute", .spawn), ("stabilize::detect", .status),
    ("stabilize::concat", .status), ("ffmpeg_wrapper::check_ffmpeg", .output),
    ("ffmpeg_wrapper::get_video_info", .output), ("video_processor::probe_stream_rate", .output),
    ("stabilize::frame_count", .output), ("color::ensure_ocio_filter", .output)]

/-- Three launches inherit standard input. Fixing `execute` alone would leave two. -/
theorem rust_launches_inheriting_stdin :
    (rustSites.filter fun s => s.2.default == .inherit).map (·.1) =
      ["ffmpeg_wrapper::execute", "stabilize::detect", "stabilize::concat"] := by decide

/-! ### The stabilised route does not notice -/

/-- `transform`: up to one attempt per entry, accepted when FFmpeg succeeded and the frame count is
that of the graded file. -/
def transform : List Timing → List Char → List α → Option (List α)
  | [], _, _ => none
  | x :: xs, inp, graded =>
    let r := encodeFrom x 0 inp graded
    if r.code = 0 ∧ r.out.length = graded.length then some r.out else transform xs r.left graded

/-- `detect`: accepted on success with a non-empty `.trf`. The filter writes a header first, so the
second test adds nothing here. Returns the frames whose motion was measured. -/
def detect : List Timing → List Char → List α → Option (List α × List Char)
  | [], _, _ => none
  | x :: xs, inp, graded =>
    let r := encodeFrom x 0 inp graded
    if r.code = 0 then some (r.out, r.left) else detect xs r.left graded

/-- `process_stabilized` for one clip: grade, detect, transform. Returns the frames of the output
and the frames whose motion was measured. -/
def stabilise (w : Wiring) (ext : List Char) (grade : Timing) (det tra : List Timing)
    (src : List α) : Option (List α × List α) :=
  let g := encodeFrom grade 0 (childStdin w ext) src
  if g.code = 0 then
    (detect det g.left g.out).bind fun (motion, left) =>
      (transform tra left g.out).map fun out => (out, motion)
  else none

/-- A `q` read during the grade shortens the file that the frame-count check compares against, so
the check passes and the run succeeds with 2 of 4 frames. -/
theorem rust_frame_check_misses_truncated_grade :
    stabilise .inherit ['q'] ⟨(· == 2), fun _ => none⟩ [⟨fun _ => true, fun _ => none⟩]
      [⟨fun _ => true, fun _ => none⟩] [0, 1, 2, 3] = some ([0, 1], [0, 1]) := by decide

/-- A `q` read during detection leaves the frame count right and half the clip without motion data.
-/
theorem rust_truncated_detection_is_accepted :
    stabilise .inherit ['q'] ⟨fun _ => false, fun _ => none⟩ [⟨(· == 2), fun _ => none⟩]
      [⟨fun _ => true, fun _ => none⟩] [0, 1, 2, 3] = some ([0, 1, 2, 3], [0, 1]) := by decide

/-! ## Target for v2: `Stdio::null()` on every launch -/

/-- With a null standard input nothing on speedy's own standard input reaches the child, whatever
the child does with what it reads. This also covers the `c` and `C` commands. -/
theorem v2_child_cannot_see_stdin {β : Type} (tool : List Char → β) (ext ext' : List Char) :
    tool (childStdin .null ext) = tool (childStdin .null ext') := rfl

/-- **S1, target.** With a null standard input, status 0 means that every frame is in the output,
for every external input, poll timing and fault; and the caller's input is untouched. -/
theorem v2_exit_zero_means_complete (ext : List Char) (x : Timing) (src : List α)
    (h : (ffmpeg .null ext x src).code = 0) :
    (ffmpeg .null ext x src).out = src ∧ callerLeft .null ext (ffmpeg .null ext x src) = ext :=
  ⟨encodeFrom_complete x src 0 [] (by simp) h, rfl⟩

theorem encodeFrom_nil_left (x : Timing) (src : List α) :
    ∀ t, (encodeFrom x t [] src).left = [] := by
  induction src with
  | nil => intro t; unfold encodeFrom; split <;> rfl
  | cons f fs ih =>
    intro t; unfold encodeFrom
    split
    · rfl
    · split <;> exact ih _

theorem detect_nil {xs : List Timing} {g m : List α} {l : List Char}
    (h : detect xs [] g = some (m, l)) : m = g ∧ l = [] := by
  induction xs with
  | nil => simp [detect] at h
  | cons x xs ih =>
    unfold detect at h
    simp only [encodeFrom_nil_left] at h
    split at h
    · next h0 =>
      simp only [Option.some.injEq, Prod.mk.injEq] at h
      exact ⟨h.1 ▸ encodeFrom_complete x g 0 [] (by simp) h0, h.2.symm⟩
    · exact ih h

theorem transform_nil {xs : List Timing} {g o : List α} (h : transform xs [] g = some o) :
    o = g := by
  induction xs with
  | nil => simp [transform] at h
  | cons x xs ih =>
    unfold transform at h
    simp only [encodeFrom_nil_left] at h
    split at h
    · next h0 =>
      simp only [Option.some.injEq] at h
      exact h ▸ encodeFrom_complete x g 0 [] (by simp) h0.1
    · exact ih h

/-- The stabilised route, target: if it succeeds, every frame is in the output and had its motion
measured, for any number of retries. -/
theorem v2_stabilised_success_is_complete {ext : List Char} {grade : Timing}
    {det tra : List Timing} {src out motion : List α}
    (h : stabilise .null ext grade det tra src = some (out, motion)) :
    out = src ∧ motion = src := by
  unfold stabilise at h
  simp only [childStdin, encodeFrom_nil_left] at h
  split at h
  · next h0 =>
    have hg := encodeFrom_complete grade src 0 [] (by simp) h0
    rw [hg] at h
    cases hd : detect det [] src with
    | none => simp [hd] at h
    | some r =>
      obtain ⟨m, l⟩ := r
      obtain ⟨rfl, rfl⟩ := detect_nil hd
      simp only [hd, Option.bind_some, Option.map_eq_some_iff, Prod.mk.injEq] at h
      obtain ⟨o, ho, rfl, rfl⟩ := h
      exact ⟨transform_nil ho, rfl⟩
  · cases h

end Speedy.Stdin
