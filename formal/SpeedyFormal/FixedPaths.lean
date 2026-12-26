import SpeedyFormal.FilterSafety

/-!
# The same-file guard and the private temp directory (fixed branch)

Models, at `5630049`:

* `ensure_output_is_not_an_input` (`speedy-core/src/video_processor.rs:591-612`), called by
  `process` before FFmpeg runs (`:508`);
* the files a run writes: the plain route (`:555-580`), the stabilised route (`:948-997`) and its
  passes (`speedy-core/src/stabilize.rs:105-266`);
* the exclusive temp directory (`video_processor.rs:948-952`);
* directory expansion (`speedy-cli/src/main.rs:440-464`).

A run is a relation, not a function: other processes may act between any two steps. What they must
not do is the hypothesis `Quiet`, which is the whole of the remaining check-to-use assumption.
-/

namespace Speedy.FixedPaths

open Speedy.Paths (Path Bytes)

/-! ## File system -/

/-- `resolve` follows `.`, `..`, symlinks and hard links to a file identity (device and inode).
`none` is a path that cannot be opened: absent, dangling, a link loop, no permission. -/
structure World where
  resolve : Path → Option Nat
  data : Nat → Bytes
  isFile : Nat → Bool
  /-- Nothing can be reached through a path that does not resolve. -/
  nested : ∀ p c, resolve p = none → resolve (p ++ c) = none

def Linked (w : World) (i : Nat) : Prop := ∃ q, w.resolve q = some i

/-! ## The guard -/

/-- `ensure_output_is_not_an_input(..).is_ok()`. `output.is_file()` is false for a missing output
and for anything that is not a regular file. `is_same_file` opens both files and compares device and
inode; when it fails, so does the run. (It also fails, and the run is refused, for an output that
exists but cannot be read. The model lets that case through, so the theorems cover more runs than
the code allows, not fewer.) -/
def fixedGuard (w : World) (inputs : List Path) (out : Path) : Bool :=
  match w.resolve out with
  | none => true
  | some o => !w.isFile o || inputs.all fun p =>
      match w.resolve p with
      | none => false
      | some i => i != o

theorem guard_separates {w : World} {inputs : List Path} {out p : Path} {i : Nat}
    (h : fixedGuard w inputs out = true) (hp : p ∈ inputs) (hi : w.resolve p = some i)
    (hf : w.isFile i = true) : w.resolve out ≠ some i := by
  intro ho
  unfold fixedGuard at h
  rw [ho] at h
  simp only [hf, Bool.not_true, Bool.false_or, List.all_eq_true] at h
  have := h p hp
  simp [hi] at this

/-- The guard refuses only when the output is an existing regular file, and either that file is an
input or an input cannot be opened (which `process` could not have used anyway). -/
theorem fixed_guard_refusal_is_justified {w : World} {inputs : List Path} {out : Path}
    (h : fixedGuard w inputs out = false) :
    ∃ o, w.resolve out = some o ∧ w.isFile o = true ∧
      ∃ p ∈ inputs, w.resolve p = some o ∨ w.resolve p = none := by
  unfold fixedGuard at h
  cases ho : w.resolve out with
  | none => simp [ho] at h
  | some o =>
    simp only [ho, Bool.or_eq_false_iff, Bool.not_eq_false', List.all_eq_false] at h
    obtain ⟨hf, p, hp, h⟩ := h
    refine ⟨o, rfl, hf, p, hp, ?_⟩
    cases hi : w.resolve p with
    | none => exact Or.inr rfl
    | some i =>
      simp only [hi, bne_iff_ne, ne_eq, Decidable.not_not] at h
      exact Or.inl (by rw [h])

/-- A new output is always accepted, so a first run into the input directory works. -/
theorem fixed_guard_accepts_new_output {w : World} (inputs : List Path) {out : Path}
    (h : w.resolve out = none) : fixedGuard w inputs out = true := by
  simp [fixedGuard, h]

/-! ## What a run does to files -/

inductive Op
  | write (p : Path) (b : Bytes)   -- open for writing (`ffmpeg -y`, `fs::write`), store `b`
  | remove (p : Path)              -- `remove_file`

def Op.path : Op → Path
  | .write p _ => p
  | .remove p => p

/-- One operation, with the inode whose contents it changed. A failed or partial encode is a
`write` of whatever bytes it left, or `failed`. -/
inductive Step : World → Op → World → Option Nat → Prop
  /-- Opening an existing file truncates it, whatever name was used. -/
  | overwrite {w w' : World} {p : Path} {b : Bytes} {i : Nat} (h : w.resolve p = some i)
      (hr : w'.resolve = w.resolve) (hd : ∀ j, j ≠ i → w'.data j = w.data j) :
      Step w (.write p b) w' (some i)
  /-- Otherwise a file with an unused inode appears, under `p` and perhaps under other names that
  lead to `p`. Names that already resolved are not affected. -/
  | create {w w' : World} {p : Path} {b : Bytes} (n : Nat) (h : w.resolve p = none)
      (fresh : ∀ q, w.resolve q ≠ some n)
      (keep : ∀ q j, w.resolve q = some j → w'.resolve q = some j)
      (new : ∀ q j, w'.resolve q = some j → w.resolve q = some j ∨ j = n)
      (hd : ∀ j, j ≠ n → w'.data j = w.data j) :
      Step w (.write p b) w' (some n)
  /-- Unlinking changes no contents and only affects names of the file it unlinks. -/
  | unlink {w w' : World} {p : Path}
      (shrink : ∀ q j, w'.resolve q = some j → w.resolve q = some j)
      (keep : ∀ q j, w.resolve q = some j → w.resolve p ≠ some j → w'.resolve q = some j)
      (hd : w'.data = w.data) :
      Step w (.remove p) w' none
  | failed {w : World} {op : Op} : Step w op w none

/-- Operations in order. Before each one, other processes may turn the world `w` into any `w1` with
`E w w1`. The run may stop early. The last index lists the inodes the run's own steps changed. -/
inductive Run (E : World → World → Prop) : World → List Op → World → List Nat → Prop
  | stop {w : World} {ops : List Op} : Run E w ops w []
  | cons {w w1 w2 w3 : World} {op : Op} {ops : List Op} {hit : Option Nat} {hits : List Nat}
      (env : E w w1) (s : Step w1 op w2 hit) (r : Run E w2 ops w3 hits) :
      Run E w (op :: ops) w3 (hit.toList ++ hits)

/-- `tempfile::Builder::tempdir`: `mkdir`, which fails if the name exists in any form. -/
structure MkdirNew (w : World) (p : Path) (w' : World) : Prop where
  absent : w.resolve p = none
  made : ∃ n, (∀ q, w.resolve q ≠ some n) ∧
    ∀ q j, w'.resolve q = some j → w.resolve q = some j ∨ j = n
  keep : ∀ q j, w.resolve q = some j → w'.resolve q = some j

/-! ## The remaining check-to-use assumption -/

/-- Paths the run writes to: the output, and anything inside its own temp directory. -/
def Target (out tmp : Path) (t : Path) : Prop := t = out ∨ ∃ c, t = tmp ++ c

/-- **The TOCTOU assumption.** Between two steps, other processes may do anything except

1. make a path the run is going to write lead to a protected file it did not lead to before
   (swap a symlink, or rename or hard-link the source over the output name);
2. remove the last name of a protected file, which would free its inode for reuse.

They may create, change and delete everything else, protected contents included. -/
structure Quiet (prot : Nat → Prop) (T : Path → Prop) (w w1 : World) : Prop where
  noRetarget : ∀ t, T t → ∀ i, prot i → w1.resolve t = some i → w.resolve t = some i
  linked : ∀ i, prot i → Linked w i → Linked w1 i

theorem Quiet.refl (prot : Nat → Prop) (T : Path → Prop) (w : World) : Quiet prot T w w :=
  ⟨fun _ _ _ _ h => h, fun _ _ h => h⟩

theorem Quiet.mono {prot : Nat → Prop} {S T : Path → Prop} {w w1 : World}
    (h : Quiet prot T w w1) (hs : ∀ t, S t → T t) : Quiet prot S w w1 :=
  ⟨fun t ht => h.noRetarget t (hs t ht), h.linked⟩

/-- Protected files exist and no write target leads to one. -/
structure Safe (prot : Nat → Prop) (T : Path → Prop) (w : World) : Prop where
  linked : ∀ i, prot i → Linked w i
  apart : ∀ t, T t → ∀ i, prot i → w.resolve t ≠ some i

theorem Safe.quiet {prot : Nat → Prop} {T : Path → Prop} {w w1 : World} (h : Safe prot T w)
    (q : Quiet prot T w w1) : Safe prot T w1 :=
  ⟨fun i hi => q.linked i hi (h.linked i hi),
   fun t ht i hi he => h.apart t ht i hi (q.noRetarget t ht i hi he)⟩

/-- A step on a target changes no protected file, and leaves every name of one in place. -/
theorem Safe.step {prot : Nat → Prop} {T : Path → Prop} {w w' : World} {op : Op}
    {hit : Option Nat} (h : Safe prot T w) (s : Step w op w' hit) (hT : T op.path) :
    Safe prot T w' ∧ (∀ i, prot i → hit ≠ some i) ∧
      ∀ q i, prot i → w.resolve q = some i → w'.resolve q = some i := by
  cases s with
  | overwrite hp hr hd =>
    refine ⟨⟨fun i hi => ?_, fun t ht i hi => ?_⟩, fun i hi he => ?_, fun q i _ hq => ?_⟩
    · obtain ⟨q, hq⟩ := h.linked i hi; exact ⟨q, by rw [hr]; exact hq⟩
    · rw [hr]; exact h.apart t ht i hi
    · exact h.apart _ hT i hi (Option.some.inj he ▸ hp)
    · rw [hr]; exact hq
  | create n hp fresh keep new hd =>
    have hn : ∀ i, prot i → i ≠ n := fun i hi he => by
      obtain ⟨q, hq⟩ := h.linked i hi; exact fresh q (he ▸ hq)
    refine ⟨⟨fun i hi => ?_, fun t ht i hi he => ?_⟩, fun i hi he => ?_, fun q i _ hq => keep q i hq⟩
    · obtain ⟨q, hq⟩ := h.linked i hi; exact ⟨q, keep q i hq⟩
    · rcases new t i he with h' | h'
      · exact h.apart t ht i hi h'
      · exact hn i hi h'
    · exact hn i hi (Option.some.inj he).symm
  | unlink shrink keep hd =>
    have k : ∀ q i, prot i → w.resolve q = some i → w'.resolve q = some i :=
      fun q i hi hq => keep q i hq (h.apart _ hT i hi)
    refine ⟨⟨fun i hi => ?_, fun t ht i hi he => ?_⟩, fun i _ => by simp, k⟩
    · obtain ⟨q, hq⟩ := h.linked i hi; exact ⟨q, k q i hi hq⟩
    · exact h.apart t ht i hi (shrink t i he)
  | failed => exact ⟨h, fun i _ => by simp, fun _ _ _ hq => hq⟩

theorem Safe.run {E : World → World → Prop} {prot : Nat → Prop} {T : Path → Prop}
    {w w' : World} {ops : List Op} {hits : List Nat} (r : Run E w ops w' hits)
    (hE : ∀ a b, E a b → Quiet prot T a b) (h : Safe prot T w) (hT : ∀ op ∈ ops, T op.path) :
    ∀ i, prot i → i ∉ hits := by
  induction r with
  | stop => intro i _; simp
  | cons env s _ ih =>
    obtain ⟨h2, h3, _⟩ := (h.quiet (hE _ _ env)).step s (hT _ List.mem_cons_self)
    have := ih h2 fun op hop => hT op (List.mem_cons_of_mem _ hop)
    intro i hi hm
    rcases List.mem_append.mp hm with hm | hm
    · exact h3 i hi (by simpa using hm)
    · exact this i hi hm

/-- Nothing existed under a freshly made directory, so its whole subtree joins the safe targets. -/
theorem Safe.mkdir {prot : Nat → Prop} {out tmp : Path} {w w' : World}
    (h : Safe prot (· = out) w) (m : MkdirNew w tmp w') : Safe prot (Target out tmp) w' := by
  obtain ⟨n, fresh, new⟩ := m.made
  have hn : ∀ i, prot i → i ≠ n := fun i hi he => by
    obtain ⟨q, hq⟩ := h.linked i hi; exact fresh q (he ▸ hq)
  refine ⟨fun i hi => ?_, fun t ht i hi he => ?_⟩
  · obtain ⟨q, hq⟩ := h.linked i hi; exact ⟨q, m.keep q i hq⟩
  · rcases new t i he with h' | h'
    · rcases ht with rfl | ⟨c, rfl⟩
      · exact h.apart t rfl i hi h'
      · rw [w.nested tmp c m.absent] at h'; cases h'
    · exact hn i hi h'

/-! ## The two routes -/

/-- How often each retried pass ran for clip `i`, and what each write left behind. -/
structure Passes where
  detect : Nat → Nat
  transform : Nat → Nat
  bytes : Path → Nat → Bytes

/-- Loop body of `process_stabilized` for clip `i`: grade, `detect`, `transform` into `dest`. -/
def clipOps (x : Passes) (tmp : Path) (i : Nat) (dest : Path) : List Op :=
  let graded := tmp ++ [s!"graded_{i}.mkv"]
  let trf := tmp ++ [s!"t_{i}.trf"]
  .write graded (x.bytes graded 0) ::
    ((List.range (x.detect i)).flatMap (fun k => [.remove trf, .write trf (x.bytes trf k)]) ++
      (List.range (x.transform i)).map (fun k => .write dest (x.bytes dest k)))

/-- `process_stabilized` for `n` clips. One clip goes straight to the output; several go to
`stab_{i}.mkv` and are then joined by `stabilize::concat`. -/
def stabOps (x : Passes) (tmp out : Path) (n : Nat) : List Op :=
  if n = 1 then clipOps x tmp 0 out
  else
    let list := tmp ++ ["concat-list.txt"]
    (List.range n).flatMap (fun i => clipOps x tmp i (tmp ++ [s!"stab_{i}.mkv"])) ++
      [.write list (x.bytes list 0), .write out (x.bytes out 0), .remove list]

theorem clipOps_targets (x : Passes) (tmp out : Path) (i : Nat) (dest : Path)
    (hd : Target out tmp dest) : ∀ op ∈ clipOps x tmp i dest, Target out tmp op.path := by
  intro op hop
  simp only [clipOps, List.mem_cons, List.mem_append, List.mem_flatMap, List.mem_map,
    List.not_mem_nil, or_false] at hop
  rcases hop with rfl | ⟨_, _, rfl | rfl⟩ | ⟨_, _, rfl⟩
  · exact Or.inr ⟨_, rfl⟩
  · exact Or.inr ⟨_, rfl⟩
  · exact Or.inr ⟨_, rfl⟩
  · exact hd

/-- Every file the stabilised route writes or removes is the output or inside the temp directory. -/
theorem stabOps_targets (x : Passes) (tmp out : Path) (n : Nat) :
    ∀ op ∈ stabOps x tmp out n, Target out tmp op.path := by
  intro op hop
  unfold stabOps at hop
  split at hop
  · exact clipOps_targets x tmp out 0 out (Or.inl rfl) op hop
  · simp only [List.mem_append, List.mem_flatMap, List.mem_cons, List.not_mem_nil, or_false] at hop
    rcases hop with ⟨i, _, hi⟩ | rfl | rfl | rfl
    · exact clipOps_targets x tmp out i _ (Or.inr ⟨_, rfl⟩) op hi
    · exact Or.inr ⟨_, rfl⟩
    · exact Or.inl rfl
    · exact Or.inr ⟨_, rfl⟩

/-- `VideoProcessor::process` on the fixed branch. `inputs` has one path (single clip) or several
(stitched); both shapes take both routes. -/
inductive FixedRun (E : World → World → Prop) (inputs : List Path) (out tmp : Path) :
    World → World → List Nat → Prop
  | refused {w : World} (g : fixedGuard w inputs out = false) : FixedRun E inputs out tmp w w []
  /-- The temp directory could not be made. -/
  | noTemp {w : World} (g : fixedGuard w inputs out = true) : FixedRun E inputs out tmp w w []
  | plain {w w' : World} {hits : List Nat} (b : Bytes) (g : fixedGuard w inputs out = true)
      (r : Run E w [.write out b] w' hits) : FixedRun E inputs out tmp w w' hits
  | stabilized {w w1 w2 w' : World} {hits : List Nat} (x : Passes)
      (g : fixedGuard w inputs out = true) (env : E w w1) (m : MkdirNew w1 tmp w2)
      (r : Run E w2 (stabOps x tmp out inputs.length) w' hits) :
      FixedRun E inputs out tmp w w' hits

/-- A run changes nothing that existed before it except, possibly, the file the output path led to.
`prot` is any set of existing files the output does not lead to. -/
theorem fixed_run_changes_only_output {E : World → World → Prop} {inputs : List Path}
    {out tmp : Path} {w w' : World} {hits : List Nat} {prot : Nat → Prop}
    (r : FixedRun E inputs out tmp w w' hits)
    (hE : ∀ a b, E a b → Quiet prot (Target out tmp) a b)
    (hl : ∀ i, prot i → Linked w i)
    (ha : fixedGuard w inputs out = true → ∀ i, prot i → w.resolve out ≠ some i) :
    ∀ i, prot i → i ∉ hits := by
  have hE1 : ∀ a b, E a b → Quiet prot (· = out) a b :=
    fun a b h => (hE a b h).mono fun _ ht => Or.inl ht
  cases r with
  | refused g => intro i _; simp
  | noTemp g => intro i _; simp
  | plain b g r =>
    exact Safe.run r hE1 ⟨hl, fun t ht i hi => ht ▸ ha g i hi⟩ (by simp [Op.path])
  | stabilized x g env m r =>
    have s0 : Safe prot (· = out) w := ⟨hl, fun t ht i hi => ht ▸ ha g i hi⟩
    exact Safe.run r hE ((s0.quiet (hE1 _ _ env)).mkdir m) (stabOps_targets x tmp out _)

/-! ## Headline results -/

/-- The files the guard protects: every regular file some input leads to when the guard runs. -/
def IsInput (w : World) (inputs : List Path) (i : Nat) : Prop :=
  ∃ p ∈ inputs, w.resolve p = some i ∧ w.isFile i = true

/-- **No input is ever overwritten.** On every route (single or stitched, stabilised or not, with
any number of retries and failures), no step of the run changes the contents of a file that an
input led to, through any mix of `..`, symlinks and hard links. The only hypothesis is `Quiet`. -/
theorem fixed_output_never_overwrites_input {E : World → World → Prop} {inputs : List Path}
    {out tmp : Path} {w w' : World} {hits : List Nat}
    (r : FixedRun E inputs out tmp w w' hits)
    (hE : ∀ a b, E a b → Quiet (IsInput w inputs) (Target out tmp) a b) :
    ∀ p ∈ inputs, ∀ i, w.resolve p = some i → w.isFile i = true → i ∉ hits := by
  intro p hp i hi hf
  refine fixed_run_changes_only_output r hE (fun j hj => ?_) (fun g j hj => ?_) i ⟨p, hp, hi, hf⟩
  · obtain ⟨q, _, hq, _⟩ := hj; exact ⟨q, hq⟩
  · obtain ⟨q, hq, hj, hjf⟩ := hj; exact guard_separates g hq hj hjf

theorem step_data {w w' : World} {op : Op} {hit : Option Nat} (s : Step w op w' hit) (j : Nat)
    (h : hit ≠ some j) : w'.data j = w.data j := by
  cases s with
  | overwrite _ _ hd => exact hd j fun e => h (by rw [e])
  | create n _ _ _ _ hd => exact hd j fun e => h (by rw [e])
  | unlink _ _ hd => rw [hd]
  | failed => rfl

/-- `hits` misses nothing: with no other process around, contents outside it are unchanged. -/
theorem run_data {w w' : World} {ops : List Op} {hits : List Nat} (r : Run Eq w ops w' hits)
    (j : Nat) (h : j ∉ hits) : w'.data j = w.data j := by
  induction r with
  | stop => rfl
  | cons env s _ ih =>
    cases env
    simp only [List.mem_append, not_or, Option.mem_toList] at h
    rw [ih h.2, step_data s j fun e => h.1 (by simp [e])]

/-- Discharging `Quiet`: when nothing else touches the disk, every input holds the same bytes after
an unstabilised run as before it. -/
theorem fixed_undisturbed_input_bytes {inputs : List Path} {out : Path} {w w' : World}
    {hits : List Nat} (b : Bytes) (g : fixedGuard w inputs out = true)
    (r : Run Eq w [.write out b] w' hits) :
    ∀ p ∈ inputs, ∀ i, w.resolve p = some i → w.isFile i = true → w'.data i = w.data i := by
  intro p hp i hi hf
  refine run_data r i (fixed_output_never_overwrites_input (tmp := []) (.plain b g r) ?_ p hp i hi hf)
  rintro a _ rfl
  exact Quiet.refl _ _ a

/-! ### The assumption is needed, and is exactly the open -/

/-- Writing changes an existing file only if the path leads to it at the moment of the open. -/
theorem hit_iff_target_resolves {w w' : World} {p : Path} {b : Bytes} {i : Nat}
    (hl : Linked w i) (s : Step w (.write p b) w' (some i)) : w.resolve p = some i := by
  cases s with
  | overwrite h _ _ => exact h
  | create n _ fresh _ _ _ => obtain ⟨q, hq⟩ := hl; exact absurd hq (fresh q)

/-- Without `Quiet` the guard cannot help: if the output passes the check and another process then
points it at an input, that input is overwritten. -/
theorem toctou_swap_hits_input {inputs : List Path} {out tmp : Path} {w w1 : World} {i : Nat}
    (b : Bytes) (g : fixedGuard w inputs out = true) (h : w1.resolve out = some i) :
    ∃ w', FixedRun (fun _ x => x = w1) inputs out tmp w w' [i] := by
  let w' : World := { w1 with data := fun j => if j = i then b else w1.data j }
  have s : Step w1 (.write out b) w' (some i) :=
    .overwrite h rfl fun j hj => ite_eq_right hj
  have r : Run (fun _ x => x = w1) w [.write out b] w' [i] :=
    Run.cons (hit := some i) (hits := []) rfl s .stop
  exact ⟨w', .plain b g r⟩

/-- The guard looks at regular files only. An output that is a device or FIFO is let through even
when it is also the input, so the main theorem is about regular files. -/
theorem guard_skips_non_regular {w : World} (inputs : List Path) {out : Path} {o : Nat}
    (h : w.resolve out = some o) (hf : w.isFile o = false) : fixedGuard w inputs out = true := by
  simp [fixedGuard, h, hf]

/-! ## The private temp directory (finding 5) -/

/-- The base commit used `create_dir_all`, which accepts an existing directory. A link planted
there under the name of an intermediate sends the write to the link's target. -/
theorem base_temp_dir_follows_planted_link {w : World} {tmp : Path} {victim : Nat} (b : Bytes)
    (planted : w.resolve (tmp ++ ["graded_0.mkv"]) = some victim) :
    ∃ w', Step w (.write (tmp ++ ["graded_0.mkv"]) b) w' (some victim) :=
  ⟨{ w with data := fun j => if j = victim then b else w.data j },
    .overwrite planted rfl fun j hj => by simp [hj]⟩

/-- On the fixed branch no file that existed before the run is written through the temp directory,
whoever owns it and whatever was planted: the only pre-existing file at risk is the one the user
named as output. -/
theorem fixed_temp_dir_never_hits_existing_file {E : World → World → Prop} {inputs : List Path}
    {out tmp : Path} {w w' : World} {hits : List Nat} {victim : Nat}
    (r : FixedRun E inputs out tmp w w' hits)
    (hE : ∀ a b, E a b → Quiet (· = victim) (Target out tmp) a b)
    (hv : Linked w victim) (ho : w.resolve out ≠ some victim) : victim ∉ hits :=
  fixed_run_changes_only_output r hE (fun _ h => h ▸ hv) (fun _ _ h => h ▸ ho) victim rfl

/-- A planted directory makes `mkdir` fail, so that name is never used. -/
theorem fixed_planted_dir_is_refused {w w' : World} {tmp : Path} {n : Nat}
    (h : w.resolve tmp = some n) : ¬ MkdirNew w tmp w' := by
  intro m; rw [m.absent] at h; cases h

/-- The stabilised case of `FixedRun` is not empty: from any world where the guard passes, the temp
directory's name is free and its parent exists, there is a run that writes the output. -/
theorem stabilized_run_exists {w : World} {input out tmp : Path} {o n : Nat} (b : Bytes)
    (g : fixedGuard w [input] out = true) (ho : w.resolve out = some o)
    (absent : w.resolve tmp = none) (fresh : ∀ q, w.resolve q ≠ some n)
    (parents : ∀ p c, p ++ c = tmp → c ≠ [] → w.resolve p ≠ none) :
    ∃ w', FixedRun Eq [input] out tmp w w' [o] := by
  let w2 : World :=
    { w with
      resolve := fun q => if q = tmp then some n else w.resolve q
      nested := by
        intro p c h
        by_cases hp : p = tmp
        · simp [hp] at h
        · simp only [hp, ite_false] at h
          by_cases hc : p ++ c = tmp
          · refine absurd h (parents p c hc ?_)
            rintro rfl; exact hp (by simpa using hc)
          · simp only [hc, ite_false]; exact w.nested p c h }
  have m : MkdirNew w tmp w2 := by
    refine ⟨absent, ⟨n, fresh, fun q j h => ?_⟩, fun q j h => ?_⟩
    · by_cases hq : q = tmp
      · simp only [w2, hq, ite_true, Option.some.injEq] at h; exact Or.inr h.symm
      · simp only [w2, hq, ite_false] at h; exact Or.inl h
    · have hq : q ≠ tmp := by rintro rfl; rw [absent] at h; cases h
      simp only [w2, hq, ite_false]; exact h
  let w' : World := { w2 with data := fun j => if j = o then b else w2.data j }
  have s : Step w2 (.write out b) w' (some o) :=
    .overwrite (m.keep out o ho) rfl fun j hj => ite_eq_right hj
  let x : Passes := ⟨fun _ => 0, fun _ => 1, fun _ _ => b⟩
  have r : Run Eq w2 (stabOps x tmp out 1) w' [o] :=
    Run.cons (hit := none) (hits := [o]) rfl .failed
      (Run.cons (hit := some o) (hits := []) rfl s .stop)
  exact ⟨w', .stabilized x g rfl m r⟩

/-! ## Directory inputs (finding 8) -/

/-- `resolve_inputs`: `dir p` is the listing when `p` is a directory. Sorting is left out; only
membership matters here. -/
def expand (dir : Path → Option (List Path)) (isVideo : Path → Bool) :
    List Path → Option (List Path)
  | [] => some []
  | p :: ps =>
    match dir p with
    | none => (expand dir isVideo ps).map (p :: ·)
    | some es =>
      if (es.filter isVideo).isEmpty then none
      else (expand dir isVideo ps).map (es.filter isVideo ++ ·)

/-- What an argument stands for: itself, or the videos in it. -/
def Names (dir : Path → Option (List Path)) (isVideo : Path → Bool) (arg f : Path) : Prop :=
  (dir arg = none ∧ f = arg) ∨ ∃ es, dir arg = some es ∧ f ∈ es ∧ isVideo f = true

theorem expand_mem {dir : Path → Option (List Path)} {isVideo : Path → Bool}
    {args files : List Path} (h : expand dir isVideo args = some files) :
    ∀ a ∈ args, ∀ f, Names dir isVideo a f → f ∈ files := by
  induction args generalizing files with
  | nil => intro a ha; cases ha
  | cons p ps ih =>
    intro a ha f hf
    unfold expand at h
    cases hr : expand dir isVideo ps with
    | none => cases hd : dir p <;> simp [hr, hd] at h
    | some rest =>
      cases hd : dir p with
      | none =>
        simp only [hr, hd, Option.map_some, Option.some.injEq] at h
        subst h
        rcases List.mem_cons.mp ha with rfl | ha
        · rcases hf with ⟨_, rfl⟩ | ⟨es, he, _⟩
          · exact List.mem_cons_self
          · rw [hd] at he; cases he
        · exact List.mem_cons_of_mem _ (ih hr a ha f hf)
      | some es =>
        simp only [hr, hd, Option.map_some] at h
        split at h
        · cases h
        simp only [Option.some.injEq] at h
        subst h
        rcases List.mem_cons.mp ha with rfl | ha
        · rcases hf with ⟨he, _⟩ | ⟨es', he, h1, h2⟩
          · rw [hd] at he; cases he
          · rw [hd] at he; cases he
            exact List.mem_append_left _ (List.mem_filter.mpr ⟨h1, h2⟩)
        · exact List.mem_append_right _ (ih hr a ha f hf)

/-- The main theorem for a command line: files named directly and videos found in directories. -/
theorem fixed_cli_never_overwrites_input {E : World → World → Prop}
    {dir : Path → Option (List Path)} {isVideo : Path → Bool} {args files : List Path}
    {out tmp : Path} {w w' : World} {hits : List Nat}
    (hx : expand dir isVideo args = some files) (r : FixedRun E files out tmp w w' hits)
    (hE : ∀ a b, E a b → Quiet (IsInput w files) (Target out tmp) a b) :
    ∀ a ∈ args, ∀ f, Names dir isVideo a f → ∀ i, w.resolve f = some i → w.isFile i = true →
      i ∉ hits :=
  fun a ha f hf => fixed_output_never_overwrites_input r hE f (expand_mem hx a ha f hf)

/-- A second run on a directory that now holds the output (under any name) is refused, so an old
result is never stitched back in. -/
theorem fixed_rerun_on_output_dir_refused {dir : Path → Option (List Path)}
    {isVideo : Path → Bool} {args files : List Path} {out a f : Path} {w : World} {o : Nat}
    (hx : expand dir isVideo args = some files) (ha : a ∈ args) (hf : Names dir isVideo a f)
    (h1 : w.resolve f = some o) (h2 : w.resolve out = some o) (h3 : w.isFile o = true) :
    fixedGuard w files out = false := by
  cases hg : fixedGuard w files out with
  | false => rfl
  | true => exact absurd h2 (guard_separates hg (expand_mem hx a ha f hf) h1 h3)

/-! ## A concrete path walk

`World.resolve` above is any function. Here it is computed from directory entries, to check that
`..`, symlinks and hard links really arrive at the same identity. -/

inductive Entry
  | hard (ino : Nat)
  | soft (target : Path)

structure Tree where
  cwd : Nat
  root : Nat
  parent : Nat → Nat
  isFile : Nat → Bool
  entry : Nat → String → Option Entry

/-- One path component, from directory `cur`. `follow` resolves a symlink target. -/
def Tree.step (t : Tree) (follow : Nat → Path → Option Nat) (cur : Nat) (c : String) :
    Option Nat :=
  if t.isFile cur then none
  else if c = "/" then some t.root
  else if c = "." then some cur
  else if c = ".." then some (t.parent cur)
  else match t.entry cur c with
    | none => none
    | some (.hard i) => some i
    | some (.soft target) => follow cur target

/-- Links nested deeper than the fuel fail, as with `ELOOP`. -/
def Tree.walk (t : Tree) : Nat → Nat → Path → Option Nat
  | 0, _, _ => none
  | n + 1, cur, p => p.foldlM (t.step (t.walk n)) cur

def Tree.world (t : Tree) (data : Nat → Bytes) : World where
  resolve := t.walk 40 t.cwd
  data := data
  isFile := t.isFile
  nested := by
    intro p c h
    simp only [Tree.walk] at h ⊢
    rw [List.foldlM_append, h]; rfl

/-- The files of the Rust test `an_output_that_is_also_an_input_is_refused_and_left_alone`
(`speedy-cli/tests/cli.rs`): `a.mp4`, `b.mp4`, `sub/hard.mp4` (hard link to `a.mp4`) and
`sub/soft.mp4` (symlink to `../a.mp4`). -/
def testTree : Tree where
  cwd := 0
  root := 0
  parent := fun _ => 0
  isFile := fun i => i = 10 || i = 11
  entry := fun d n =>
    if d = 0 ∧ n = "a.mp4" then some (.hard 10)
    else if d = 0 ∧ n = "b.mp4" then some (.hard 11)
    else if d = 0 ∧ n = "sub" then some (.hard 1)
    else if d = 1 ∧ n = "hard.mp4" then some (.hard 10)
    else if d = 1 ∧ n = "soft.mp4" then some (.soft ["..", "a.mp4"])
    else none

def testWorld : World := testTree.world fun _ => []

/-- Every alias is refused, for a single clip, a stitch, and a directory listing. -/
theorem fixed_guard_refuses_every_alias :
    ∀ out ∈ [["a.mp4"], [".", "a.mp4"], ["sub", "..", "a.mp4"], ["sub", "hard.mp4"],
        ["sub", "soft.mp4"], ["/", "a.mp4"]],
      ∀ inputs ∈ [[["a.mp4"]], [["b.mp4"], ["a.mp4"]], [[".", "a.mp4"], [".", "b.mp4"]]],
        fixedGuard testWorld inputs out = false := by decide

/-- A new name, and an existing file that is not an input, are accepted. -/
theorem fixed_guard_accepts_other_outputs :
    fixedGuard testWorld [["a.mp4"]] ["out.mp4"] = true ∧
      fixedGuard testWorld [["a.mp4"]] ["b.mp4"] = true := by decide

end Speedy.FixedPaths
