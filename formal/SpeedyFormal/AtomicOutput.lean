import SpeedyFormal.InodeFs
import SpeedyFormal.FfmpegStdin

/-!
# Publishing the output (S3)

Models, at `5630049`, the passes that write the final output path: the plain route
(`speedy-core/src/video_processor.rs:555-581`), `stabilize::transform` with its retries
(`stabilize.rs:177-207`) and `stabilize::concat` (`stabilize.rs:235-265`). Each runs `ffmpeg -y` on
the output path itself. speedy has no `--force` flag; an existing output is always replaced.

The section "Target" is a requirement for the v2 pass: encode to an exclusively created file in the
output's directory, then rename it. It describes no existing Rust code.

The output is entry `N` of directory inode `D`. Interruption means that a process died, not that the
machine lost power.

**What the output may be.** The theorems about what is under the output name assume
`RegularOrAbsent`: a regular file, or nothing. That goes for `rust_output_is_last_attempt` and the
two theorems after it (spelled out there), `v2_success_only_adds_output`,
`v2_interrupted_output_is_old_or_complete`, `v2_still_needs_the_input_check`,
`v2_run_is_all_or_nothing`, `atomic_rename_alone_publishes_truncated_clip` and
`v2_renamed_input_loses_its_last_name`. The theorems about a failed run, about the temporary file
and about other files' contents hold for any output the model has. The model has no devices or FIFOs.
-/

namespace Speedy.AtomicOutput

open Speedy.InodeFs

/-- Nothing at this name, or a regular file: no symlink, directory, device or FIFO. -/
def RegularOrAbsent (w : Fs) (d : Nat) (s : String) : Prop :=
  lookup w d s = none ∨
    ∃ i u sh st b, lookup w d s = some i ∧ w i = some ⟨u, sh, st, .file b⟩

/-! ## The code at `5630049` -/

/-- `ffmpeg -y` on the output path, once per attempt that got as far as opening it. `bs` is what
each of them left in the file, all of it or part of it. A run that fails earlier (probing, or the
grade and detection passes of the stabilised route, which write to the temp directory) is `bs = []`:
the old file is intact. `n` is an unused inode, for a new output. -/
def rustRun (me : Nat) (w : Fs) (n D : Nat) (N : String) (bs : List Bytes) : Fs :=
  bs.foldl (fun w b => (write me w n D N b).getD w) w

theorem rust_write_shows {me n D u : Nat} {w : Fs} {N : String} {sh st : Bool}
    {e : String → Option Nat} (b : Bytes) (hD : w D = some ⟨u, sh, st, .dir e⟩)
    (hN : (w n = none ∧ lookup w D N = none) ∨
      ∃ i u sh st b, lookup w D N = some i ∧ w i = some ⟨u, sh, st, .file b⟩) :
    ∃ w' e' i u' sh' st', write me w n D N b = some w' ∧ w' D = some ⟨u, sh, st, .dir e'⟩ ∧
      lookup w' D N = some i ∧ w' i = some ⟨u', sh', st', .file b⟩ := by
  rcases hN with ⟨hn, h⟩ | ⟨i, u', sh', st', old, h, hi⟩
  · exact ⟨_, _, n, _, _, _, write_new hD h n b, mkNode_parent hD hn ..,
      by simp [lookup_mkNode hD hn], mkNode_new ..⟩
  · have hDi : D ≠ i := by rintro rfl; rw [hD] at hi; cases hi
    have wD := set_other w (some ⟨u', sh', st', .file b⟩) hDi
    exact ⟨_, e, i, _, _, _, write_existing h hi n b, wD.trans hD, (lookup_congr wD N).trans h,
      set_same ..⟩

/-- **S3.** At `5630049`, after one or more attempts that opened the output, the output path holds
whatever the last one left, complete or not. -/
theorem rust_output_is_last_attempt {me n D u : Nat} {N : String} {sh st : Bool} (b : Bytes)
    (bs : List Bytes) : ∀ {w : Fs} {e : String → Option Nat}, w D = some ⟨u, sh, st, .dir e⟩ →
      ((w n = none ∧ lookup w D N = none) ∨
        ∃ i u sh st b, lookup w D N = some i ∧ w i = some ⟨u, sh, st, .file b⟩) →
      readFile (rustRun me w n D N (bs ++ [b])) D [N] = some b := by
  induction bs with
  | nil =>
    intro w e hD hN
    obtain ⟨w', _, _, _, _, _, hw, _, h2, h3⟩ := rust_write_shows (me := me) b hD hN
    simp only [rustRun, List.nil_append, List.foldl_cons, List.foldl_nil, hw, Option.getD_some]
    exact read_name h2 h3
  | cons c cs ih =>
    intro w e hD hN
    obtain ⟨w', _, i, u', sh', st', hw, h1, h2, h3⟩ := rust_write_shows (me := me) c hD hN
    have := ih h1 (Or.inr ⟨i, u', sh', st', c, h2, h3⟩)
    simpa only [rustRun, List.cons_append, List.foldl_cons, hw, Option.getD_some] using this

/-- An encode that dies over an existing output destroys the previous result. -/
theorem rust_failed_encode_destroys_previous_output {me n D i u u' : Nat} {w : Fs} {N : String}
    {sh st sh' st' : Bool} {e : String → Option Nat} {old part : Bytes}
    (hD : w D = some ⟨u, sh, st, .dir e⟩) (h : lookup w D N = some i)
    (hi : w i = some ⟨u', sh', st', .file old⟩) (hp : part ≠ old) :
    readFile w D [N] = some old ∧ readFile (rustRun me w n D N [part]) D [N] = some part ∧
      readFile (rustRun me w n D N [part]) D [N] ≠ readFile w D [N] := by
  have r0 := read_name h hi
  have r1 := rust_output_is_last_attempt (me := me) (n := n) part [] hD
    (Or.inr ⟨i, u', sh', st', old, h, hi⟩)
  rw [List.nil_append] at r1
  exact ⟨r0, r1, by rw [r0, r1]; simpa using hp⟩

/-- An encode that dies on a new output leaves a partial file under the final name. -/
theorem rust_failed_encode_leaves_partial_output {me n D u : Nat} {w : Fs} {N : String}
    {sh st : Bool} {e : String → Option Nat} (part : Bytes) (hs : N ≠ "/")
    (hD : w D = some ⟨u, sh, st, .dir e⟩) (hn : w n = none) (h : lookup w D N = none) :
    readFile w D [N] = none ∧ readFile (rustRun me w n D N [part]) D [N] = some part :=
  ⟨read_absent h hs, rust_output_is_last_attempt part [] hD (Or.inl ⟨hn, h⟩)⟩

/-! ## Target for v2: temporary sibling, then rename -/

/-- Fixed for one run: the directory of the output, its name, the temporary name, the inode that the
exclusive create returned, and the user. -/
structure Run where
  D : Nat
  N : String
  T : String
  n : Nat
  me : Nat

inductive Op
  /-- One `ffmpeg -y` on the temporary path, which leaves `b`, complete or not. -/
  | encode (b : Bytes)
  /-- `rename(T, N)`. Over a directory it fails, changes nothing, and is followed by the clean-up.
  (What an interruption between the two leaves is the state before the rename.) -/
  | publish
  /-- `unlink(T)`, on every handled failure. -/
  | discard

def tempNode (r : Run) (b : Bytes) : Node := ⟨r.me, false, false, .file b⟩

def cleanUp (r : Run) (w : Fs) : Fs := set (setEntry w r.D r.T none) r.n none

/-- FFmpeg opens the temporary file by name, following whatever is there. -/
def apply (r : Run) (w : Fs) : Op → Fs
  | .encode b => (write r.me w r.n r.D r.T b).getD w
  | .publish => if isDir w r.D r.N then cleanUp r w else rename w r.D r.T r.N
  | .discard => cleanUp r w

def exec (r : Run) (w : Fs) (ops : List Op) : Fs := ops.foldl (apply r) w

/-- After the exclusive create and an encode that left `b`. -/
def staged (r : Run) (w : Fs) (b : Bytes) : Fs := mkNode w r.D r.T r.n (tempNode r b)

/-- The new output, complete, under its final name, and no other change. -/
def published (r : Run) (w : Fs) (b : Bytes) : Fs := mkNode w r.D r.N r.n (tempNode r b)

/-- The attempts of a run (retries reuse the temporary file), then `publish` if the last one
succeeded and `discard` if not. A rename that fails for a reason the model does not have, such as a
directory that became read-only, changes nothing and is followed by the clean-up: that run is
`ok = false`. -/
def program (bs : List Bytes) (ok : Bool) : List Op :=
  bs.map .encode ++ [if ok then .publish else .discard]

/-- What holds when the temporary file is made. `free` and `fresh` come from `O_EXCL`; `ne` is a
check speedy has to make, since a random name could equal the name of a new output. -/
structure Start (r : Run) (w : Fs) : Prop where
  dir : ∃ u sh st e, w r.D = some ⟨u, sh, st, .dir e⟩
  free : lookup w r.D r.T = none
  fresh : w r.n = none
  ne : r.T ≠ r.N

/-- The temporary file is not an input and not the output: its name and its inode are both new. -/
theorem v2_temp_is_neither_input_nor_output {r : Run} {w : Fs} (h : Start r w) :
    r.T ≠ r.N ∧ (∀ s i, lookup w r.D s = some i → s ≠ r.T) ∧ ∀ i, w i ≠ none → i ≠ r.n :=
  ⟨h.ne, fun s i hs e => (by rw [e, h.free] at hs; cases hs), fun i hi e => hi (e ▸ h.fresh)⟩

theorem apply_encode {r : Run} {w : Fs} (h : Start r w) (a b : Bytes) :
    apply r (staged r w a) (.encode b) = staged r w b := by
  obtain ⟨u, sh, st, e, hD⟩ := h.dir
  have l : lookup (staged r w a) r.D r.T = some r.n := by simp [staged, lookup_mkNode hD h.fresh]
  have := write_existing (me := r.me) l (mkNode_new w r.D r.n r.T (tempNode r a)) r.n b
  simp only [apply, this, Option.getD_some]
  simp only [staged, mkNode, set_set, tempNode]

theorem exec_encodes {r : Run} {w : Fs} (h : Start r w) (bs : List Bytes) : ∀ a,
    ∃ b, exec r (staged r w a) (bs.map .encode) = staged r w b := by
  induction bs with
  | nil => exact fun a => ⟨a, rfl⟩
  | cons c cs ih =>
    intro a
    obtain ⟨b, hb⟩ := ih c
    exact ⟨b, by rw [← hb, List.map_cons, exec, List.foldl_cons, apply_encode h]; rfl⟩

theorem apply_discard {r : Run} {w : Fs} (h : Start r w) (a : Bytes) :
    apply r (staged r w a) .discard = w := by
  obtain ⟨u, sh, st, e, hD⟩ := h.dir
  have ht : e r.T = none := by have := h.free; simpa [lookup, hD] using this
  have hs : staged r w a r.D =
      some ⟨u, sh, st, .dir fun x => if x = r.T then some r.n else e x⟩ :=
    mkNode_parent hD h.fresh ..
  funext j
  simp only [apply, cleanUp]
  by_cases h1 : j = r.n
  · rw [h1, set_same, h.fresh]
  · rw [set_other _ _ h1]
    by_cases h2 : j = r.D
    · rw [h2, hD]
      simp only [setEntry, hs, set_same, Option.some.injEq, Node.mk.injEq, true_and, Kind.dir.injEq]
      funext x
      by_cases hx : x = r.T <;> simp [hx, ht]
    · rw [setEntry_other _ _ _ h2]
      exact mkNode_other w r.T _ h1 h2

theorem RegularOrAbsent.not_dir {w : Fs} {d : Nat} {s : String} (h : RegularOrAbsent w d s) :
    isDir w d s = false := by
  rcases h with h | ⟨i, u, sh, st, b, h, hi⟩
  · simp [isDir, h]
  · simp [isDir, h, hi]

/-- Making the temporary file does not change whether the output name is a directory. -/
theorem isDir_staged {r : Run} {w : Fs} (h : Start r w) (a : Bytes) :
    isDir (staged r w a) r.D r.N = isDir w r.D r.N := by
  obtain ⟨u, sh, st, e, hD⟩ := h.dir
  have l : lookup (staged r w a) r.D r.N = lookup w r.D r.N := by
    simp [staged, lookup_mkNode hD h.fresh, h.ne.symm]
  unfold isDir
  rw [l]
  cases lookup w r.D r.N with
  | none => rfl
  | some i =>
    simp only [Option.bind_some]
    by_cases h1 : i = r.n
    · rw [h1, h.fresh, staged, mkNode_new]; rfl
    · by_cases h2 : i = r.D
      · rw [h2, hD, staged, mkNode_parent hD h.fresh]
      · rw [staged, mkNode_other w _ _ h1 h2]

theorem apply_publish {r : Run} {w : Fs} (h : Start r w) (hN : isDir w r.D r.N = false)
    (a : Bytes) : apply r (staged r w a) .publish = published r w a := by
  obtain ⟨u, sh, st, e, hD⟩ := h.dir
  have ht : e r.T = none := by have := h.free; simpa [lookup, hD] using this
  have l : lookup (staged r w a) r.D r.T = some r.n := by simp [staged, lookup_mkNode hD h.fresh]
  have hs : staged r w a r.D =
      some ⟨u, sh, st, .dir fun x => if x = r.T then some r.n else e x⟩ :=
    mkNode_parent hD h.fresh ..
  have hp : published r w a r.D =
      some ⟨u, sh, st, .dir fun x => if x = r.N then some r.n else e x⟩ :=
    mkNode_parent hD h.fresh ..
  funext j
  simp only [apply, isDir_staged h, hN, Bool.false_eq_true, ite_false, rename, l]
  by_cases h2 : j = r.D
  · rw [h2, hp]
    simp only [setEntry, hs, set_same, Option.some.injEq, Node.mk.injEq, true_and, Kind.dir.injEq]
    funext x
    by_cases hx : x = r.T
    · simp [hx, ht, h.ne]
    · simp [hx]
  · rw [setEntry_other _ _ _ h2, setEntry_other _ _ _ h2]
    by_cases h1 : j = r.n
    · rw [h1]; simp only [staged, published, mkNode_new]
    · simp only [staged, published, mkNode_other w _ _ h1 h2]

/-- **S3, target, handled failure.** However many attempts ran and whatever they left, a failed run
gives back exactly the file system it started from: old output intact or still absent, no temporary
file. -/
theorem v2_failed_run_changes_nothing {r : Run} {w : Fs} (h : Start r w) (bs : List Bytes) :
    exec r (staged r w []) (program bs false) = w := by
  obtain ⟨b, hb⟩ := exec_encodes h bs []
  simp only [program, exec, List.foldl_append] at hb ⊢
  rw [hb]
  exact apply_discard h b

/-- **S3, target, failed rename.** Every attempt may have succeeded; if the output name is a
directory the rename fails, and the run still gives back exactly the file system it started from. -/
theorem v2_failed_rename_changes_nothing {r : Run} {w : Fs} (h : Start r w)
    (hN : isDir w r.D r.N = true) (bs : List Bytes) :
    exec r (staged r w []) (program bs true) = w := by
  obtain ⟨b, hb⟩ := exec_encodes h bs []
  simp only [program, exec, List.foldl_append] at hb ⊢
  rw [hb]
  simp only [ite_true, List.foldl_cons, List.foldl_nil, apply, isDir_staged h, hN]
  exact apply_discard h b

theorem exec_publishes {r : Run} {w : Fs} (h : Start r w) (hN : isDir w r.D r.N = false)
    (bs : List Bytes) (b : Bytes) :
    exec r (staged r w []) (program (bs ++ [b]) true) = published r w b := by
  obtain ⟨a, ha⟩ := exec_encodes h bs []
  simp only [program, exec, List.map_append, List.foldl_append, List.map_cons, List.map_nil,
    List.foldl_cons, List.foldl_nil, ite_true] at ha ⊢
  rw [ha, apply_encode h, apply_publish h hN]

/-- **S3, target, success.** Over a regular file or a free name, a successful run differs from the
start in one thing: the output name now leads to a new file with exactly what the last attempt
wrote. No temporary name is left. -/
theorem v2_success_only_adds_output {r : Run} {w : Fs} (h : Start r w)
    (hN : RegularOrAbsent w r.D r.N) (bs : List Bytes) (b : Bytes) :
    exec r (staged r w []) (program (bs ++ [b]) true) = published r w b ∧
      readFile (published r w b) r.D [r.N] = some b ∧ lookup (published r w b) r.D r.T = none := by
  obtain ⟨u, sh, st, e, hD⟩ := h.dir
  refine ⟨exec_publishes h hN.not_dir bs b, read_name (i := r.n) ?_ (mkNode_new ..), ?_⟩
  · simp [published, lookup_mkNode hD h.fresh]
  · simp [published, lookup_mkNode hD h.fresh, h.ne, h.free]

/-- Where a run can be after any number of its steps, whatever the output name is. -/
theorem exec_take {r : Run} {w : Fs} (h : Start r w) (bs : List Bytes) (b : Bytes) (ok : Bool)
    (k : Nat) : (∃ a, exec r (staged r w []) ((program (bs ++ [b]) ok).take k) = staged r w a) ∨
      exec r (staged r w []) ((program (bs ++ [b]) ok).take k) = w ∨
      (ok = true ∧ exec r (staged r w []) ((program (bs ++ [b]) ok).take k) = published r w b) := by
  by_cases hk : k ≤ (bs ++ [b]).length
  · left
    have : (program (bs ++ [b]) ok).take k = ((bs ++ [b]).take k).map .encode := by
      rw [program, List.take_append_of_le_length (by simpa using hk), List.map_take]
    rw [this]
    exact exec_encodes h _ []
  · right
    have : (program (bs ++ [b]) ok).take k = program (bs ++ [b]) ok :=
      List.take_of_length_le (by simp only [program, List.length_append, List.length_map] at hk ⊢
                                 simp only [List.length_cons, List.length_nil] at hk ⊢; omega)
    rw [this]
    cases ok
    · exact Or.inl (v2_failed_run_changes_nothing h _)
    · cases hN : isDir w r.D r.N
      · exact Or.inr ⟨rfl, exec_publishes h hN bs b⟩
      · exact Or.inl (v2_failed_rename_changes_nothing h hN _)

/-- Reading a regular or absent name that a new node under another name does not touch. -/
theorem read_mkNode_other {w : Fs} {d n : Nat} {s x : String} {nd : Node}
    (hd : ∃ u sh st e, w d = some ⟨u, sh, st, .dir e⟩) (hn : w n = none) (hx : x ≠ s)
    (hs : x ≠ "/") (h : RegularOrAbsent w d x) :
    readFile (mkNode w d s n nd) d [x] = readFile w d [x] := by
  obtain ⟨u, sh, st, e, hd⟩ := hd
  have l := lookup_mkNode hd hn s x nd
  rw [ite_eq_right hx] at l
  rcases h with h | ⟨i, u', sh', st', b, h, hi⟩
  · rw [read_absent h hs, read_absent (l.trans h) hs]
  · have h1 : i ≠ n := by rintro rfl; rw [hn] at hi; cases hi
    have h2 : i ≠ d := by rintro rfl; rw [hd] at hi; cases hi
    rw [read_name h hi, read_name (l.trans h) ((mkNode_other w s nd h1 h2).trans hi)]

/-- **S3, target, interruption.** Killed after any number of steps, the run leaves the output path
as it was, or holding the complete new output; the second only if the encode had succeeded. -/
theorem v2_interrupted_output_is_old_or_complete {r : Run} {w : Fs} (h : Start r w)
    (hN : RegularOrAbsent w r.D r.N) (hs : r.N ≠ "/") (bs : List Bytes) (b : Bytes) (ok : Bool)
    (k : Nat) :
    let w' := exec r (staged r w []) ((program (bs ++ [b]) ok).take k)
    readFile w' r.D [r.N] = readFile w r.D [r.N] ∨
      (ok = true ∧ readFile w' r.D [r.N] = some b) := by
  intro w'
  rcases exec_take h bs b ok k with ⟨a, ha⟩ | ha | ⟨hok, ha⟩
  · exact Or.inl (by simp only [w', ha]; exact read_mkNode_other h.dir h.fresh h.ne.symm hs hN)
  · exact Or.inl (by simp only [w', ha])
  · exact Or.inr ⟨hok, by simp only [w', ha]; exact (v2_success_only_adds_output h hN bs b).2.1⟩

/-- **S3, target, inputs.** At every point of every run, all files that existed keep their contents,
and every name except the output's still leads where it did. So an input in any directory, the
output's own included, reads the same throughout, as long as it is not the output itself. -/
theorem v2_input_is_never_overwritten {r : Run} {w : Fs} (h : Start r w) (bs : List Bytes)
    (b : Bytes) (ok : Bool) (k : Nat) :
    let w' := exec r (staged r w []) ((program (bs ++ [b]) ok).take k)
    (∀ i, w i ≠ none → bytesAt w' i = bytesAt w i) ∧
      ∀ d s i u sh st c, (d, s) ≠ (r.D, r.N) → lookup w d s = some i →
        w i = some ⟨u, sh, st, .file c⟩ → readFile w' d [s] = some c := by
  have key : ∀ (x : String) (nd : Node), (∀ i, w i ≠ none → bytesAt (mkNode w r.D x r.n nd) i =
      bytesAt w i) ∧ ∀ d s i u sh st c, (d, s) ≠ (r.D, x) → lookup w d s = some i →
        w i = some ⟨u, sh, st, .file c⟩ → readFile (mkNode w r.D x r.n nd) d [s] = some c := by
    intro x nd
    obtain ⟨u0, sh0, st0, e, hD⟩ := h.dir
    refine ⟨fun i hi => bytesAt_mkNode w x nd fun e => hi (e ▸ h.fresh), ?_⟩
    intro d s i u sh st c hne hl hi
    have h1 : i ≠ r.n := by intro e; rw [e, h.fresh] at hi; cases hi
    have h2 : i ≠ r.D := by intro e; rw [e, hD] at hi; cases hi
    have h3 : d ≠ r.n := by intro e; simp [lookup, e, h.fresh] at hl
    refine read_name (i := i) ?_ ((mkNode_other w x nd h1 h2).trans hi)
    by_cases hd : d = r.D
    · subst hd
      rw [lookup_mkNode hD h.fresh, ite_eq_right fun e => hne (by rw [e]), hl]
    · rw [lookup_congr (mkNode_other w x nd h3 hd), hl]
  intro w'
  rcases exec_take h bs b ok k with ⟨a, ha⟩ | ha | ⟨_, ha⟩
  · simp only [w', ha]
    refine ⟨(key r.T _).1, fun d s i u sh st c _ hl hi => (key r.T _).2 d s i u sh st c ?_ hl hi⟩
    intro e
    simp only [Prod.mk.injEq] at e
    rw [e.1, e.2, h.free] at hl; cases hl
  · simp only [w', ha]
    exact ⟨fun _ _ => trivial, fun d s i u sh st c _ hl hi => read_name hl hi⟩
  · simp only [w', ha]; exact key r.N _

/-! ### With other processes running -/

/-- The run's steps in order, with anything `E` allows before each. It may stop early. -/
inductive Shared (E : Fs → Fs → Prop) (r : Run) : Fs → List Op → Fs → Prop
  | stop {w : Fs} {ops : List Op} : Shared E r w ops w
  | cons {w w1 w' : Fs} {op : Op} {ops : List Op} (env : E w w1)
      (rest : Shared E r (apply r w1 op) ops w') : Shared E r w (op :: ops) w'

/-- The temporary name leads to the run's own file. -/
def OwnTemp (r : Run) (w : Fs) : Prop :=
  lookup w r.D r.T = some r.n ∧ ∃ u sh st b, w r.n = some ⟨u, sh, st, .file b⟩

/-- **A link swapped in under the output name after the check cannot make the run overwrite an
input.** Other processes may do anything, such as making the output name a symlink or a hard link to
an input, except take the temporary name away or change the watched file `i` themselves. No step of
the run changes the bytes of inode `i`. At `5630049` such a swap is enough to overwrite an input
(`FixedPaths.toctou_swap_hits_input`).

This is about bytes, not names. **Still assumed: no other process renames an input over the output
path after the check.** Then the output name is the input's only name, the run's rename takes it
away, and the kernel frees the file (`v2_renamed_input_loses_its_last_name`). `InodeFs` has no link
counts, so here the inode merely stays behind without a name, bytes unchanged. -/
theorem v2_output_swap_cannot_hit_input {E : Fs → Fs → Prop} {r : Run} {w w' : Fs} {i : Nat}
    {bs : List Bytes} {ok : Bool} (hE : ∀ a b, E a b → OwnTemp r a → OwnTemp r b)
    (hi : ∀ a b, E a b → bytesAt b i = bytesAt a i) (hne : i ≠ r.n) (h : OwnTemp r w)
    (run : Shared E r w (program bs ok) w') : bytesAt w' i = bytesAt w i := by
  induction bs generalizing w with
  | nil =>
    cases run with
    | stop => rfl
    | cons env rest =>
      rw [← hi _ _ env]
      cases rest
      have hc : ∀ v, bytesAt (cleanUp r v) i = bytesAt v i := fun v =>
        (bytesAt_set_other _ _ hne).trans (bytesAt_setEntry ..)
      cases ok
      · exact hc _
      · simp only [ite_true, apply]
        split
        · exact hc _
        · exact bytesAt_rename ..
  | cons b bs ih =>
    cases run with
    | stop => rfl
    | cons env rest =>
      rename_i w1
      obtain ⟨hl, u, sh, st, c, hf⟩ := hE _ _ env h
      have e : apply r w1 (.encode b) = set w1 r.n (some ⟨u, sh, st, .file b⟩) := by
        simp only [apply, write_existing hl hf, Option.getD_some]
      have hDn : r.D ≠ r.n := by intro x; simp [lookup, x, hf] at hl
      rw [e] at rest
      have := ih ⟨(lookup_congr (set_other _ _ hDn) _).trans hl, u, sh, st, b, set_same ..⟩ rest
      rw [this, ← hi _ _ env]
      exact bytesAt_set_other _ _ hne

/-! ## What the target does not give, or needs from elsewhere -/

/-- What `v2_output_swap_cannot_hit_input` leaves open. If another process has renamed input `i`
over the output path, so that the output name is its only name, a successful run leaves `i` without
any name. Its bytes are unchanged in the model; a real file system frees it. -/
theorem v2_renamed_input_loses_its_last_name {r : Run} {w : Fs} {i : Nat} (h : Start r w)
    (hN : RegularOrAbsent w r.D r.N) (hi : w i ≠ none)
    (only : ∀ d s, lookup w d s = some i ↔ d = r.D ∧ s = r.N) (b : Bytes) :
    let w' := exec r (staged r w []) (program [b] true)
    (∀ d s, lookup w' d s ≠ some i) ∧ bytesAt w' i = bytesAt w i := by
  intro w'
  obtain ⟨u, sh, st, e, hD⟩ := h.dir
  have hin : i ≠ r.n := fun e => hi (e ▸ h.fresh)
  have hw : w' = published r w b := (v2_success_only_adds_output h hN [] b).1
  rw [hw]
  refine ⟨fun d s hs => ?_, bytesAt_mkNode w r.N _ hin⟩
  by_cases hd : d = r.D
  · rw [hd, published, lookup_mkNode hD h.fresh] at hs
    split at hs
    · exact hin (Option.some.inj hs).symm
    · next hx => exact hx ((only _ _).1 hs).2
  · by_cases hn : d = r.n
    · rw [hn, published] at hs
      simp [lookup, mkNode_new, tempNode] at hs
    · rw [published, lookup_congr (mkNode_other w r.N _ hn hd)] at hs
      exact hd ((only _ _).1 hs).1

/-- The same-file check has to stay. If the output *is* an input, a successful run still replaces
it. -/
theorem v2_still_needs_the_input_check {r : Run} {w : Fs} (h : Start r w)
    (hN : RegularOrAbsent w r.D r.N) {src b : Bytes} (hb : b ≠ src)
    (hr : readFile w r.D [r.N] = some src) :
    readFile (exec r (staged r w []) (program [b] true)) r.D [r.N] ≠ readFile w r.D [r.N] := by
  have := v2_success_only_adds_output h hN [] b
  rw [List.nil_append] at this
  rw [this.1, this.2.1, hr]
  simpa using hb

/-- Clean-up needs a live process. Killed before its last step, a run leaves the temporary file. -/
theorem v2_killed_run_leaves_temp {r : Run} {w : Fs} (h : Start r w) (bs : List Bytes) :
    lookup (exec r (staged r w []) (bs.map .encode)) r.D r.T = some r.n := by
  obtain ⟨u, sh, st, e, hD⟩ := h.dir
  obtain ⟨b, hb⟩ := exec_encodes h bs []
  rw [hb]
  simp [staged, lookup_mkNode hD h.fresh]

/-- `is_video_file` (`speedy-cli/src/main.rs:467-476`) on the characters of a file name, whose stem
must not be empty. -/
def isVideo (name : List Char) : Bool :=
  match name.reverse.span (· != '.') with
  | (ext, _ :: _ :: _) => ["mp4", "mov", "m4v", "mkv", "avi", "webm"].any fun v =>
      v.toList == (ext.reverse.map Char.toLower)
  | _ => false

def tempPrefix : List Char := ".speedy-tmp-".toList

/-- FFmpeg picks the container from the extension, so the temporary name has to keep it. Then a
leftover counts as a clip the next time the directory is an input: `resolve_inputs` has to skip the
prefix. -/
theorem v2_leftover_temp_is_taken_for_a_clip :
    isVideo (tempPrefix ++ "x7Kq2a.mp4".toList) = true ∧
      isVideo (tempPrefix ++ "x7Kq2a.partial".toList) = false := by decide

/-- The output is `out.mp4`, a symlink to `real.mp4`, which holds `[1]`. -/
def linked : Fs
  | 1 => some ⟨1000, false, false, .dir fun s =>
      if s = "out.mp4" then some 2 else if s = "real.mp4" then some 3 else none⟩
  | 2 => some ⟨1000, false, false, .link ["real.mp4"]⟩
  | 3 => some ⟨1000, false, false, .file [1]⟩
  | _ => none

/-- `5630049` writes through an output symlink. A plain rename replaces the link and leaves the file
it pointed to as it was. To keep today's behaviour, resolve the output first and work in the
directory of the real file. -/
theorem v2_rename_replaces_an_output_symlink :
    readFile (rustRun 1000 linked 9 1 "out.mp4" [[7]]) 1 ["real.mp4"] = some [7] ∧
      let r : Run := ⟨1, "out.mp4", "t", 9, 1000⟩
      readFile (exec r (staged r linked []) (program [[7]] true)) 1 ["out.mp4"] = some [7] ∧
        readFile (exec r (staged r linked []) (program [[7]] true)) 1 ["real.mp4"] = some [1] := by
  decide

/-! ### S3 needs S1 -/

/-- One attempt: FFmpeg's result decides between rename and clean-up. `file` is the container's
bytes for a list of frames. -/
def runOnce {α : Type} (r : Run) (w : Fs) (file : List α → Bytes) (e : Stdin.Exit α) : Fs :=
  exec r (staged r w []) (program [file e.out] (e.code == 0))

/-- **S1 and S3 together, target.** With a null standard input and an output that is a regular file
or absent, a run ends either with the complete encode under the output name and no temporary file,
or with nothing changed at all. -/
theorem v2_run_is_all_or_nothing {α : Type} {r : Run} {w : Fs} (h : Start r w)
    (hN : RegularOrAbsent w r.D r.N) (file : List α → Bytes) (ext : List Char)
    (x : Stdin.Timing) (src : List α) :
    let e := Stdin.ffmpeg .null ext x src
    (e.code = 0 ∧ runOnce r w file e = published r w (file src) ∧
        readFile (runOnce r w file e) r.D [r.N] = some (file src)) ∨
      (e.code ≠ 0 ∧ runOnce r w file e = w) := by
  intro e
  by_cases h0 : e.code = 0
  · have hs := (Stdin.v2_exit_zero_means_complete ext x src h0).1
    have he : runOnce r w file e = published r w (file src) := by
      simp only [runOnce, h0, beq_self_eq_true, show e.out = src from hs]
      exact (v2_success_only_adds_output h hN [] _).1
    exact Or.inl ⟨h0, he, by rw [he]; exact (v2_success_only_adds_output h hN [] _).2.1⟩
  · refine Or.inr ⟨h0, ?_⟩
    have : (e.code == 0) = false := by simpa using h0
    simp only [runOnce, this]
    exact v2_failed_run_changes_nothing h _

/-- With an inherited standard input, temporary file and rename publish a truncated clip over a good
one: FFmpeg reported success. -/
theorem atomic_rename_alone_publishes_truncated_clip {α : Type} {r : Run} {w : Fs} (h : Start r w)
    (hN : RegularOrAbsent w r.D r.N) (file : List α → Bytes) (src : List α) (k : Nat)
    (hk : k < src.length) :
    ∃ x : Stdin.Timing, readFile (runOnce r w file (Stdin.ffmpeg .inherit ['q'] x src)) r.D [r.N] =
      some (file (src.take k)) := by
  obtain ⟨x, h0, ho, _⟩ := Stdin.rust_stdin_q_truncates_silently src k hk
  refine ⟨x, ?_⟩
  simp only [runOnce, h0, ho, beq_self_eq_true]
  rw [show [file (src.take k)] = [] ++ [file (src.take k)] from rfl,
    (v2_success_only_adds_output h hN [] _).1]
  exact (v2_success_only_adds_output h hN [] _).2.1

/-- A directory under the output name can be met too: `v2_failed_rename_changes_nothing` is not
vacuous. -/
theorem dir_output_exists : ∃ (r : Run) (w : Fs), Start r w ∧ isDir w r.D r.N = true :=
  ⟨⟨1, "out", "t", 9, 1000⟩, fun
    | 1 => some ⟨1000, false, false, .dir fun s => if s = "out" then some 2 else none⟩
    | 2 => some ⟨1000, false, false, .dir fun _ => none⟩
    | _ => none, ⟨⟨_, _, _, _, rfl⟩, rfl, rfl, by decide⟩, rfl⟩

/-- `Start` can be met, with an existing output: the target theorems are not vacuous. -/
theorem start_exists : Start ⟨1, "real.mp4", "t", 9, 1000⟩ linked ∧
    RegularOrAbsent linked 1 "real.mp4" :=
  ⟨⟨⟨_, _, _, _, rfl⟩, rfl, rfl, by decide⟩, Or.inr ⟨3, _, _, _, _, rfl, rfl⟩⟩

end Speedy.AtomicOutput
