import SpeedyFormal.InodeFs

/-!
# The built-in LUT cache (#16)

Models, at `5630049`, `user_cache_dir` and `embedded_lut`
(`speedy-core/src/video_processor.rs:1079-1121`), used by `get_profile_lut` (`:452-468`) and read
back by FFmpeg's `lut3d` (`:845-855`).

The section "Target" is a requirement for the v2 pass. It describes no existing Rust code.

**Assumed, not proved:** the path of the temp directory keeps leading to the same directory. The
theorems start at the inode `t` that `TMPDIR` led to, and FFmpeg's walk is modelled from there. If
another user can rename or replace `TMPDIR` itself or a directory above it, they can put their own
tree in its place, whatever the mode of `t`. Every directory above `t` has to be `Guarded` too, as
`/` is for `/tmp`, and a symlink on the way has to belong to a trusted user.
-/

namespace Speedy.LutCache

open Speedy.InodeFs

/-! ## Where the cache is -/

inductive CacheRoot
  | xdg (v : String)
  | home (v : String)
  | localAppData (v : String)
  /-- The system temp directory, shared by all users. -/
  | tmp
  deriving DecidableEq

def nonEmpty (v : Option String) : Option String := v.filter fun s => s != ""

def userCacheDir (xdg home appdata : Option String) : CacheRoot :=
  match nonEmpty xdg, nonEmpty home, nonEmpty appdata with
  | some v, _, _ => .xdg v
  | none, some v, _ => .home v
  | none, none, some v => .localAppData v
  | none, none, none => .tmp

/-- The shared directory is used exactly when none of the three variables has a value. -/
theorem rust_cache_is_shared_tmp_iff (xdg home appdata : Option String) :
    userCacheDir xdg home appdata = .tmp ↔
      nonEmpty xdg = none ∧ nonEmpty home = none ∧ nonEmpty appdata = none := by
  unfold userCacheDir
  split <;> simp_all

/-! ## The code at `5630049` -/

/-- `embedded_lut` once `speedy/luts` exists under the cache directory `c`; `create_dir_all` accepts
it, whoever made it. `tmp` is `<name>.<pid>.tmp`. Returns whether a path to the LUT was handed on.
(If `speedy/luts` does not exist, the real code creates it; the model stops there. It also leaves
out a directory under the final name, over which the real rename fails.) -/
def rustEmbeddedLut (me : Nat) (w : Fs) (n c : Nat) (name tmp : String) (lut : Bytes) : Fs × Bool :=
  if readFile w c ["speedy", "luts", name] = some lut then (w, true)
  else match resolve w c ["speedy", "luts"] with
    | none => (w, false)
    | some d => match write me w n d tmp lut with
      | none => (w, false)
      | some w1 => (rename w1 d tmp name, true)

/-- User 1000 runs speedy. User 666 is anyone else on the machine. -/
def trusted (u : Nat) : Prop := u = 0 ∨ u = 1000

def rootDir : Node := ⟨0, false, false, .dir fun s =>
  if s = "tmp" then some 1 else if s = "home" then some 4 else none⟩

def tmpDir (e : String → Option Nat) : Node := ⟨0, true, true, .dir e⟩

def homeDir : Node := ⟨1000, false, false, .dir fun s => if s = "notes.txt" then some 5 else none⟩

/-- Before: an empty sticky `/tmp`, and a private file of the user. -/
def clean : Fs
  | 0 => some rootDir
  | 1 => some (tmpDir fun _ => none)
  | 4 => some homeDir
  | 5 => some ⟨1000, false, false, .file [1, 2, 3]⟩
  | _ => none

/-- User 666 has made `/tmp/speedy/luts` and put a link to the user's file under the temporary name
of process 4242. -/
def planted : Fs
  | 0 => some rootDir
  | 1 => some (tmpDir fun s => if s = "speedy" then some 2 else none)
  | 2 => some ⟨666, false, false, .dir fun s => if s = "luts" then some 3 else none⟩
  | 3 => some ⟨666, true, false, .dir fun s =>
      if s = "dlog.cube.4242.tmp" then some 6 else none⟩
  | 4 => some homeDir
  | 5 => some ⟨1000, false, false, .file [1, 2, 3]⟩
  | 6 => some ⟨666, false, false, .link ["/", "home", "notes.txt"]⟩
  | _ => none

theorem planted_is_reachable : Foreign trusted clean planted := by
  constructor
  · intro i nd h _ hs
    match i with
    | 0 | 4 | 5 => exact h
    | 1 => cases h; cases hs
    | 2 | 3 | 6 => cases h
    | _ + 7 => cases h
  · intro d u sh e h _
    match d with
    | 1 => cases h; exact ⟨_, rfl, fun _ _ _ h => by cases h⟩
    | 0 | 4 | 5 => cases h
    | 2 | 3 | 6 => cases h
    | _ + 7 => cases h

/-- **#16, writing.** Another user, with no rights to the user's files, makes speedy replace one of
them with the text of the LUT. -/
theorem rust_planted_link_clobbers_user_file (lut : Bytes) :
    readFile clean 0 ["home", "notes.txt"] = some [1, 2, 3] ∧ Foreign trusted clean planted ∧
      readFile (rustEmbeddedLut 1000 planted 9 1 "dlog.cube" "dlog.cube.4242.tmp" lut).1 0
        ["home", "notes.txt"] = some lut :=
  ⟨rfl, planted_is_reachable, rfl⟩

/-- User 666 owns the cache, and the file in it has the bytes `b`. -/
def cached (b : Bytes) : Fs
  | 0 => some rootDir
  | 1 => some (tmpDir fun s => if s = "speedy" then some 2 else none)
  | 2 => some ⟨666, false, false, .dir fun s => if s = "luts" then some 3 else none⟩
  | 3 => some ⟨666, false, false, .dir fun s => if s = "dlog.cube" then some 6 else none⟩
  | 4 => some homeDir
  | 5 => some ⟨1000, false, false, .file [1, 2, 3]⟩
  | 6 => some ⟨666, false, false, .file b⟩
  | _ => none

theorem cached_can_change (a b : Bytes) : Foreign trusted (cached a) (cached b) := by
  constructor
  · intro i nd h ho _
    match i with
    | 0 | 1 | 2 | 3 | 4 | 5 => exact h
    | 6 => cases h; simp [trusted] at ho
    | _ + 7 => cases h
  · intro d u sh e h _
    match d with
    | 1 => cases h; exact ⟨_, rfl, fun _ _ _ h _ _ => h⟩
    | 0 | 2 | 3 | 4 | 5 | 6 => cases h
    | _ + 7 => cases h

/-- **#16, reading.** The contents check passes, speedy hands the path on, the owner of the file
then changes it, and FFmpeg grades with their LUT. Comparing the contents first does not help. -/
theorem rust_checked_lut_is_swapped_before_ffmpeg_reads (lut evil : Bytes) :
    rustEmbeddedLut 1000 (cached lut) 9 1 "dlog.cube" "dlog.cube.4242.tmp" lut =
        (cached lut, true) ∧
      Foreign trusted (cached lut) (cached evil) ∧
      readFile (cached evil) 1 ["speedy", "luts", "dlog.cube"] = some evil := by
  refine ⟨?_, cached_can_change _ _, rfl⟩
  have : readFile (cached lut) 1 ["speedy", "luts", "dlog.cube"] = some lut := rfl
  simp [rustEmbeddedLut, this]

/-! ## Target for v2: a private directory or file per run

Every step below allows any number of steps of other users before and after it. Nothing is assumed
about them beyond `Foreign`, and that the path to the temp directory `t` is out of their reach (see
the top of this file). -/

def privateDir (me : Nat) : Node := ⟨me, false, false, .dir fun _ => none⟩

/-- Write `b` to `name` inside directory `s` of `t`. -/
def writeIn (me : Nat) (w : Fs) (m t : Nat) (s name : String) (b : Bytes) : Option Fs :=
  (resolve w t [s]).bind fun d => write me w m d name b

/-- **#16, target (`tempfile::TempDir`, mode 0700).** `mkdir` of an unused name in a guarded temp
directory, then the LUT is written inside, then FFmpeg reads it by path. No existing name or file is
changed, only the run's own directory, and FFmpeg gets exactly the built-in LUT. -/
theorem v2_private_dir_lut_is_ours {tr : Nat → Prop} {me t n m : Nat} {s name : String}
    {lut : Bytes} {w1 w3 : Fs} (hme : tr me) (ht : Guarded tr w1 t) (hs : lookup w1 t s = none)
    (hn : w1 n = none) (f : Foreigns tr (mkNode w1 t s n (privateDir me)) w3) (hm : w3 m = none) :
    (∀ i, i ≠ t → w1 i ≠ none → mkNode w1 t s n (privateDir me) i = w1 i) ∧
      (∀ x i, lookup w1 t x = some i → lookup (mkNode w1 t s n (privateDir me)) t x = some i) ∧
      ∃ w4, writeIn me w3 m t s name lut = some w4 ∧
        (∀ i, i ≠ n → w3 i ≠ none → w4 i = w3 i) ∧
        ∀ w5, Foreigns tr w4 w5 → readFile w5 t [s, name] = some lut := by
  obtain ⟨u, sh, st, e, hd, hu, hst⟩ := ht
  have htn : t ≠ n := by rintro rfl; rw [hd] at hn; cases hn
  have h2 : Held tr (mkNode w1 t s n (privateDir me)) t s n (privateDir me) := by
    refine ⟨⟨u, sh, st, _, mkNode_parent hd hn s _, hu, hst⟩, ?_, mkNode_new .., hme, rfl⟩
    simp [lookup_mkNode hd hn]
  have h3 := h2.foreigns f
  have hmn : m ≠ n := by rintro rfl; rw [h3.node] at hm; cases hm
  have r3 : resolve w3 t [s] = some n := by
    rw [resolve_cons h3.entry h3.node (by simp [privateDir]), resolve_nil]
  have hw := write_new (me := me) h3.node (s := name) (by simp [lookup, h3.node, privateDir]) m lut
  refine ⟨fun i hi hx => mkNode_other w1 s _ (fun e => hx (e ▸ hn)) hi, fun x i hx => ?_,
    mkNode w3 n name m ⟨me, false, false, .file lut⟩, ?_, ?_, ?_⟩
  · rw [lookup_mkNode hd hn, ite_eq_right fun e => by rw [e, hs] at hx; cases hx]; exact hx
  · simp only [writeIn, r3, Option.bind_some]; exact hw
  · intro i hi hx
    exact mkNode_other w3 name _ (fun e => hx (e ▸ hm)) hi
  · intro w5 f5
    let full : Node := ⟨me, false, false, .dir fun x => if x = name then some m else none⟩
    have wn : mkNode w3 n name m ⟨me, false, false, .file lut⟩ n = some full := by
      simp [mkNode, set_other _ _ (Ne.symm hmn), setEntry, h3.node, privateDir, set_same, full]
    have htm : t ≠ m := by
      rintro rfl; obtain ⟨_, _, _, _, h, _⟩ := h3.parent; rw [h] at hm; cases hm
    have wt := mkNode_other w3 name ⟨me, false, false, .file lut⟩ htm htn
    have h4 : Held tr (mkNode w3 n name m ⟨me, false, false, .file lut⟩) t s n full := by
      refine ⟨?_, by rw [lookup_congr wt]; exact h3.entry, wn, hme, rfl⟩
      obtain ⟨u, sh, st, e, h, r⟩ := h3.parent
      exact ⟨u, sh, st, e, by rw [wt]; exact h, r⟩
    have h5 := h4.foreigns f5
    have hf := f5.priv (mkNode_new w3 n m name ⟨me, false, false, .file lut⟩) hme rfl
    have l : lookup w5 n name = some m := by simp [lookup, h5.node, full]
    simp [readFile, resolve_cons h5.entry h5.node (by simp [full]), resolve_cons l hf (by simp),
      resolve_nil, bytesAt, hf]

/-- **#16, target (`tempfile::NamedTempFile`, mode 0600).** `O_EXCL` creates the file under an
unused name (`hs`), and it is filled through its handle, which is the inode itself. Creating it
changes no existing node but the temp directory, and there every existing name still leads where it
did; filling it writes no other node. FFmpeg, opening the name later, gets exactly the built-in LUT.
-/
theorem v2_named_temp_file_lut_is_ours {tr : Nat → Prop} {me t n : Nat} {s : String} {lut : Bytes}
    {w1 w3 w5 : Fs} (hme : tr me) (ht : Guarded tr w1 t) (hs : lookup w1 t s = none)
    (hn : w1 n = none)
    (f : Foreigns tr (mkNode w1 t s n ⟨me, false, false, .file []⟩) w3)
    (f5 : Foreigns tr (set w3 n (some ⟨me, false, false, .file lut⟩)) w5) :
    (∀ i, i ≠ t → w1 i ≠ none → mkNode w1 t s n ⟨me, false, false, .file []⟩ i = w1 i) ∧
      (∀ x i, lookup w1 t x = some i →
        lookup (mkNode w1 t s n ⟨me, false, false, .file []⟩) t x = some i) ∧
      (∀ i, i ≠ n → set w3 n (some ⟨me, false, false, .file lut⟩) i = w3 i) ∧
      readFile w5 t [s] = some lut := by
  obtain ⟨u, sh, st, e, hd, hu, hst⟩ := ht
  have htn : t ≠ n := by rintro rfl; rw [hd] at hn; cases hn
  have h2 : Held tr (mkNode w1 t s n ⟨me, false, false, .file []⟩) t s n
      ⟨me, false, false, .file []⟩ := by
    refine ⟨⟨u, sh, st, _, mkNode_parent hd hn s _, hu, hst⟩, ?_, mkNode_new .., hme, rfl⟩
    simp [lookup_mkNode hd hn]
  have h3 := h2.foreigns f
  have wt := set_other w3 (some ⟨me, false, false, .file lut⟩) htn
  have h4 : Held tr (set w3 n (some ⟨me, false, false, .file lut⟩)) t s n
      ⟨me, false, false, .file lut⟩ := by
    refine ⟨?_, by rw [lookup_congr wt]; exact h3.entry, set_same .., hme, rfl⟩
    obtain ⟨u, sh, st, e, h, r⟩ := h3.parent
    exact ⟨u, sh, st, e, by rw [wt]; exact h, r⟩
  have h5 := h4.foreigns f5
  refine ⟨fun i hi hx => mkNode_other w1 s _ (fun e => hx (e ▸ hn)) hi, fun x i hx => ?_,
    fun i hi => set_other w3 _ hi, read_name h5.entry h5.node⟩
  rw [lookup_mkNode hd hn, ite_eq_right fun e => by rw [e, hs] at hx; cases hx]; exact hx

/-- Whatever was planted under a name, `mkdir` and `O_EXCL` never use that name: they need it free.
-/
theorem v2_planted_name_is_not_free : lookup planted 1 "speedy" ≠ none := by decide

/-- The hypotheses of the two targets hold in an ordinary sticky `/tmp`: they are not vacuous. -/
theorem v2_private_dir_start_exists : trusted 1000 ∧ Guarded trusted clean 1 ∧
    lookup clean 1 "speedy-x7Kq2a" = none ∧ clean 9 = none :=
  ⟨Or.inr rfl, ⟨_, _, _, _, rfl, Or.inl rfl, Or.inl rfl⟩, rfl, rfl⟩

/-! ### What the target depends on -/

/-- The temp directory has to be sticky or private. If others can write to it and it is not sticky,
they move the 0700 directory aside and put their own in its place. -/
theorem v2_needs_sticky_or_private_parent {tr : Nat → Prop} {w : Fs} {t u a b : Nat}
    {e : String → Option Nat} (evil : Bytes) (s name : String)
    (ht : w t = some ⟨u, true, false, .dir e⟩) (ha : w a = none) (hb : w b = none) (hab : a ≠ b) :
    ∃ w', Foreign tr w w' ∧ readFile w' t [s, name] = some evil :=
  foreign_can_plant evil s name 666 ht (Or.inl rfl) ha hb hab

/-- The temp handle has to live until FFmpeg has exited. Once it is dropped the name is free, even
in a sticky directory, and anyone can take it. Today `get_profile_lut` returns a bare `PathBuf`. -/
theorem v2_handle_must_outlive_ffmpeg {tr : Nat → Prop} {w : Fs} {t u a b : Nat} {st : Bool}
    {e : String → Option Nat} (evil : Bytes) (s name : String)
    (ht : w t = some ⟨u, true, st, .dir e⟩) (ha : w a = none) (hb : w b = none) (hab : a ≠ b) :
    ∃ w', Foreign tr (setEntry w t s none) w' ∧ readFile w' t [s, name] = some evil := by
  have hat : a ≠ t := by rintro rfl; rw [ht] at ha; cases ha
  have hbt : b ≠ t := by rintro rfl; rw [ht] at hb; cases hb
  refine foreign_can_plant (d := t) (u := u) (st := st) evil s name 666
    (by simp [setEntry, ht, set_same]; rfl)
    (Or.inr (by simp [lookup_setEntry ht])) (by rw [setEntry_other _ _ _ hat]; exact ha)
    (by rw [setEntry_other _ _ _ hbt]; exact hb) hab

end Speedy.LutCache
