import SpeedyFormal.FilterSafety

/-!
# A small file system with owners

`FixedPaths` treats path resolution as an arbitrary function and assumes what other processes leave
alone. The LUT cache (#16) and output publication (S3) turn on who may change which directory entry,
so this module has inodes, directory entries, symlinks, owners and the two permission bits that
matter, and says what another user can do.

Left out: `..` (see `FixedPaths.Tree`), read permission, groups, ACLs, mount points, link counts,
and other processes of the same user or of root.
-/

namespace Speedy.InodeFs

export Speedy.Paths (Path Bytes)

inductive Kind
  | file (b : Bytes)
  | dir (e : String → Option Nat)
  | link (target : Path)

/-- `shared`: users other than the owner may write. `sticky`: in this directory only the owner of an
entry's file (or of the directory) may remove or rename the entry, as in `/tmp`. -/
structure Node where
  owner : Nat
  shared : Bool
  sticky : Bool
  kind : Kind

/-- Inode table. Inode 0 is `/`. -/
abbrev Fs := Nat → Option Node

def set (w : Fs) (i : Nat) (nd : Option Node) : Fs := fun j => if j = i then nd else w j

def lookup (w : Fs) (d : Nat) (s : String) : Option Nat :=
  match w d with
  | some ⟨_, _, _, .dir e⟩ => e s
  | _ => none

def setEntry (w : Fs) (d : Nat) (s : String) (o : Option Nat) : Fs :=
  match w d with
  | some ⟨u, sh, st, .dir e⟩ => set w d (some ⟨u, sh, st, .dir fun x => if x = s then o else e x⟩)
  | _ => w

/-- A new inode `n` under the name `s` in directory `d`. -/
def mkNode (w : Fs) (d : Nat) (s : String) (n : Nat) (nd : Node) : Fs :=
  set (setEntry w d s (some n)) n (some nd)

def bytesAt (w : Fs) (i : Nat) : Option Bytes :=
  match w i with
  | some ⟨_, _, _, .file b⟩ => some b
  | _ => none

/-! ## Path walk -/

/-- One component from directory `cur`; `follow` resolves a symlink's target. -/
def comp (w : Fs) (follow : Nat → Path → Option Nat) (cur : Nat) (c : String) : Option Nat :=
  match lookup w cur c with
  | none => if c = "/" then some 0 else none
  | some i =>
    match w i with
    | some ⟨_, _, _, .link t⟩ => follow cur t
    | _ => some i

/-- Links nested deeper than the fuel fail, as with `ELOOP`. -/
def walk (w : Fs) : Nat → Nat → Path → Option Nat
  | 0, _, _ => none
  | k + 1, cur, p => p.foldlM (comp w (walk w k)) cur

def resolve (w : Fs) (d : Nat) (p : Path) : Option Nat := walk w 40 d p

/-- What a reader that opens `p` from directory `d` gets. -/
def readFile (w : Fs) (d : Nat) (p : Path) : Option Bytes := (resolve w d p).bind (bytesAt w)

/-- `open(O_WRONLY|O_CREAT|O_TRUNC)` by user `me` and a write of `b`. An existing name is followed,
through symlinks, to a file whose contents are replaced. A free name gets the new inode `n`. (The
kernel would create the target of a dangling link; here that write fails, which only makes the
defects below harder to show.) -/
def write (me : Nat) (w : Fs) (n d : Nat) (s : String) (b : Bytes) : Option Fs :=
  match lookup w d s with
  | none =>
    match w d with
    | some ⟨_, _, _, .dir _⟩ => some (mkNode w d s n ⟨me, false, false, .file b⟩)
    | _ => none
  | some _ =>
    match resolve w d [s] with
    | none => none
    | some i =>
      match w i with
      | some ⟨u, sh, st, .file _⟩ => some (set w i (some ⟨u, sh, st, .file b⟩))
      | _ => none

/-- The name `s` is a directory itself, not a symlink to one. -/
def isDir (w : Fs) (d : Nat) (s : String) : Bool :=
  match (lookup w d s).bind w with
  | some ⟨_, _, _, .dir _⟩ => true
  | _ => false

/-- `rename(a, b)` of a file inside directory `d`: `b` is replaced, not followed. The real call
fails when `b` is a directory; a caller for which that can happen has to test `isDir` first. -/
def rename (w : Fs) (d : Nat) (a b : String) : Fs :=
  match lookup w d a with
  | none => w
  | some i => setEntry (setEntry w d b (some i)) d a none

/-! ## What another user can do -/

/-- One step of users outside `tr` (`tr` is this user and root). They may do anything except

* change a node owned by a trusted user that is not `shared`;
* in a sticky directory of a trusted user, remove or replace an entry for a trusted user's file, or
  change the directory's own owner and mode. -/
structure Foreign (tr : Nat → Prop) (w w' : Fs) : Prop where
  priv : ∀ i nd, w i = some nd → tr nd.owner → nd.shared = false → w' i = some nd
  stick : ∀ d u sh e, w d = some ⟨u, sh, true, .dir e⟩ → tr u →
    ∃ e', w' d = some ⟨u, sh, true, .dir e'⟩ ∧
      ∀ s i nd, e s = some i → w i = some nd → tr nd.owner → e' s = some i

inductive Foreigns (tr : Nat → Prop) : Fs → Fs → Prop
  | refl {w : Fs} : Foreigns tr w w
  | step {a b c : Fs} (h : Foreigns tr a b) (f : Foreign tr b c) : Foreigns tr a c

/-- A directory in which other users cannot take a name away: a trusted user's, and sticky or not
writable by others. -/
def Guarded (tr : Nat → Prop) (w : Fs) (d : Nat) : Prop :=
  ∃ u sh st e, w d = some ⟨u, sh, st, .dir e⟩ ∧ tr u ∧ (st = true ∨ sh = false)

/-- The name `s` in a guarded directory leads to `n`, a trusted user's private node `nd`. -/
structure Held (tr : Nat → Prop) (w : Fs) (d : Nat) (s : String) (n : Nat) (nd : Node) : Prop where
  parent : Guarded tr w d
  entry : lookup w d s = some n
  node : w n = some nd
  own : tr nd.owner
  priv : nd.shared = false

theorem Held.foreign {tr : Nat → Prop} {w w' : Fs} {d n : Nat} {s : String} {nd : Node}
    (h : Held tr w d s n nd) (f : Foreign tr w w') : Held tr w' d s n nd := by
  obtain ⟨u, sh, st, e, hd, hu, hs⟩ := h.parent
  have he : e s = some n := by have := h.entry; simpa [lookup, hd] using this
  have hn := f.priv n nd h.node h.own h.priv
  rcases hs with rfl | rfl
  · obtain ⟨e', hd', k⟩ := f.stick d u sh e hd hu
    exact ⟨⟨u, sh, true, e', hd', hu, Or.inl rfl⟩,
      by simp [lookup, hd', k s n nd he h.node h.own], hn, h.own, h.priv⟩
  · have hd' := f.priv d _ hd hu rfl
    exact ⟨⟨u, false, st, e, hd', hu, Or.inr rfl⟩, by simp [lookup, hd', he], hn, h.own, h.priv⟩

theorem Held.foreigns {tr : Nat → Prop} {w w' : Fs} {d n : Nat} {s : String} {nd : Node}
    (h : Held tr w d s n nd) (f : Foreigns tr w w') : Held tr w' d s n nd := by
  induction f with
  | refl => exact h
  | step _ f ih => exact ih.foreign f

theorem Foreigns.priv {tr : Nat → Prop} {w w' : Fs} (f : Foreigns tr w w') {i : Nat} {nd : Node}
    (h : w i = some nd) (ho : tr nd.owner) (hs : nd.shared = false) : w' i = some nd := by
  induction f with
  | refl => exact h
  | step _ f ih => exact f.priv i nd ih ho hs

/-! ## Lemmas -/

theorem set_same (w : Fs) (i : Nat) (nd : Option Node) : set w i nd i = nd := by simp [set]

theorem set_other (w : Fs) {i j : Nat} (nd : Option Node) (h : j ≠ i) : set w i nd j = w j := by
  simp [set, h]

theorem set_set (w : Fs) (i : Nat) (a b : Option Node) : set (set w i a) i b = set w i b := by
  funext j; by_cases h : j = i <;> simp [set, h]

theorem setEntry_other (w : Fs) {d j : Nat} (s : String) (o : Option Nat) (h : j ≠ d) :
    setEntry w d s o j = w j := by
  have : setEntry w d s o = w ∨ ∃ nd, setEntry w d s o = set w d nd := by
    unfold setEntry; split
    · exact Or.inr ⟨_, rfl⟩
    · exact Or.inl rfl
  rcases this with e | ⟨nd, e⟩ <;> rw [e]
  exact set_other w nd h

theorem bytesAt_set_other (w : Fs) {i j : Nat} (nd : Option Node) (h : j ≠ i) :
    bytesAt (set w i nd) j = bytesAt w j := by simp [bytesAt, set_other w nd h]

theorem bytesAt_setEntry (w : Fs) (d : Nat) (s : String) (o : Option Nat) (i : Nat) :
    bytesAt (setEntry w d s o) i = bytesAt w i := by
  by_cases h : i = d
  · subst h
    unfold setEntry
    split
    · next hd => simp [bytesAt, set_same, hd]
    · rfl
  · simp [bytesAt, setEntry_other w s o h]

theorem bytesAt_rename (w : Fs) (d : Nat) (a b : String) (i : Nat) :
    bytesAt (rename w d a b) i = bytesAt w i := by
  unfold rename; split
  · rfl
  · rw [bytesAt_setEntry, bytesAt_setEntry]

theorem lookup_setEntry {w : Fs} {d u : Nat} {sh st : Bool} {e : String → Option Nat}
    (hd : w d = some ⟨u, sh, st, .dir e⟩) (s x : String) (o : Option Nat) :
    lookup (setEntry w d s o) d x = if x = s then o else lookup w d x := by
  simp [setEntry, hd, lookup, set_same]

theorem lookup_congr {w w' : Fs} {d : Nat} (h : w' d = w d) (s : String) :
    lookup w' d s = lookup w d s := by simp [lookup, h]

/-- A component that is not a symlink. -/
theorem resolve_cons {w : Fs} {d i : Nat} {s : String} {p : Path} {nd : Node}
    (h : lookup w d s = some i) (hi : w i = some nd) (hl : ∀ t, nd.kind ≠ .link t) :
    resolve w d (s :: p) = resolve w i p := by
  obtain ⟨u, sh, st, k⟩ := nd
  have : comp w (walk w 39) d s = some i := by
    unfold comp
    rw [h]
    cases k with
    | link t => exact absurd rfl (hl t)
    | file b => simp [hi]
    | dir e => simp [hi]
  show (s :: p).foldlM (comp w (walk w 39)) d = p.foldlM (comp w (walk w 39)) i
  rw [List.foldlM_cons, this]; rfl

theorem resolve_nil (w : Fs) (d : Nat) : resolve w d [] = some d := rfl

theorem read_name {w : Fs} {d i u : Nat} {s : String} {sh st : Bool} {b : Bytes}
    (h : lookup w d s = some i) (hi : w i = some ⟨u, sh, st, .file b⟩) :
    readFile w d [s] = some b := by
  simp [readFile, resolve_cons h hi (by simp), resolve_nil, bytesAt, hi]

theorem read_absent {w : Fs} {d : Nat} {s : String} (h : lookup w d s = none) (hs : s ≠ "/") :
    readFile w d [s] = none := by
  have c : comp w (walk w 39) d s = none := by simp [comp, h, hs]
  have r : resolve w d [s] = none := by
    show [s].foldlM (comp w (walk w 39)) d = none
    rw [List.foldlM_cons, c]; rfl
  rw [readFile, r]; rfl

/-- Writing to a name that is a regular file replaces that file's contents. -/
theorem write_existing {me : Nat} {w : Fs} {d i u : Nat} {s : String} {sh st : Bool} {old : Bytes}
    (h : lookup w d s = some i) (hi : w i = some ⟨u, sh, st, .file old⟩) (n : Nat) (b : Bytes) :
    write me w n d s b = some (set w i (some ⟨u, sh, st, .file b⟩)) := by
  simp [write, h, resolve_cons h hi (by simp), resolve_nil, hi]

theorem write_new {me : Nat} {w : Fs} {d u : Nat} {s : String} {sh st : Bool}
    {e : String → Option Nat} (hd : w d = some ⟨u, sh, st, .dir e⟩) (h : lookup w d s = none)
    (n : Nat) (b : Bytes) :
    write me w n d s b = some (mkNode w d s n ⟨me, false, false, .file b⟩) := by
  simp [write, h, hd]

theorem mkNode_other (w : Fs) {d n i : Nat} (s : String) (nd : Node) (h : i ≠ n) (hd : i ≠ d) :
    mkNode w d s n nd i = w i := by
  simp [mkNode, set_other _ _ h, setEntry_other w s _ hd]

theorem mkNode_new (w : Fs) (d n : Nat) (s : String) (nd : Node) :
    mkNode w d s n nd n = some nd := set_same ..

theorem mkNode_parent {w : Fs} {d n u : Nat} {sh st : Bool} {e : String → Option Nat}
    (hd : w d = some ⟨u, sh, st, .dir e⟩) (hn : w n = none) (s : String) (nd : Node) :
    mkNode w d s n nd d =
      some ⟨u, sh, st, .dir fun x => if x = s then some n else e x⟩ := by
  have : d ≠ n := by rintro rfl; rw [hd] at hn; cases hn
  simp only [mkNode, set_other _ _ this, setEntry, hd, set_same]

theorem lookup_mkNode {w : Fs} {d n u : Nat} {sh st : Bool} {e : String → Option Nat}
    (hd : w d = some ⟨u, sh, st, .dir e⟩) (hn : w n = none) (s x : String) (nd : Node) :
    lookup (mkNode w d s n nd) d x = if x = s then some n else lookup w d x := by
  have : d ≠ n := by rintro rfl; rw [hd] at hn; cases hn
  rw [← lookup_setEntry hd s x (some n)]
  exact lookup_congr (set_other _ _ this) x

theorem bytesAt_mkNode (w : Fs) {d n i : Nat} (s : String) (nd : Node) (h : i ≠ n) :
    bytesAt (mkNode w d s n nd) i = bytesAt w i := by
  rw [mkNode, bytesAt_set_other _ _ h, bytesAt_setEntry]

/-- Another user can put a file of theirs under `s/name` when they can write to the directory and
the name `s` is free or not protected by the sticky bit. -/
theorem foreign_can_plant {tr : Nat → Prop} {w : Fs} {d u a b : Nat} {st : Bool}
    {e : String → Option Nat} (evil : Bytes) (s name : String) (them : Nat)
    (hd : w d = some ⟨u, true, st, .dir e⟩) (free : st = false ∨ lookup w d s = none)
    (ha : w a = none) (hb : w b = none) (hab : a ≠ b) :
    ∃ w', Foreign tr w w' ∧ readFile w' d [s, name] = some evil := by
  let inner : Node := ⟨them, false, false, .dir fun x => if x = name then some b else none⟩
  let bad : Node := ⟨them, false, false, .file evil⟩
  have hda : d ≠ a := by rintro rfl; rw [hd] at ha; cases ha
  have hdb : d ≠ b := by rintro rfl; rw [hd] at hb; cases hb
  let w' : Fs := set (mkNode w d s a inner) b (some bad)
  have wd : w' d = some ⟨u, true, st, .dir fun x => if x = s then some a else e x⟩ := by
    simp [w', mkNode, set_other _ _ hdb, set_other _ _ hda, setEntry, hd, set_same]
  have wa : w' a = some inner := by simp [w', set_other _ _ hab, mkNode_new]
  have wb : w' b = some bad := set_same ..
  have wo : ∀ i, i ≠ a → i ≠ b → i ≠ d → w' i = w i := fun i h1 h2 h3 => by
    simp [w', set_other _ _ h2, mkNode_other w s inner h1 h3]
  refine ⟨w', ⟨fun i nd hi _ hs => ?_, fun d' u' sh e0 hi _ => ?_⟩, ?_⟩
  · have h1 : i ≠ a := by rintro rfl; rw [ha] at hi; cases hi
    have h2 : i ≠ b := by rintro rfl; rw [hb] at hi; cases hi
    have h3 : i ≠ d := by rintro rfl; rw [hd] at hi; cases hi; cases hs
    rw [wo i h1 h2 h3]; exact hi
  · have h1 : d' ≠ a := by rintro rfl; rw [ha] at hi; cases hi
    have h2 : d' ≠ b := by rintro rfl; rw [hb] at hi; cases hi
    by_cases h3 : d' = d
    · subst h3
      rw [hd] at hi
      cases hi
      refine ⟨_, wd, fun s' i nd hs' _ _ => ?_⟩
      have : s' ≠ s := by
        rintro rfl
        rcases free with h | h
        · cases h
        · simp [lookup, hd, hs'] at h
      simp [this, hs']
    · exact ⟨e0, by rw [wo d' h1 h2 h3]; exact hi, fun _ _ _ h _ _ => h⟩
  · have l1 : lookup w' d s = some a := by simp [lookup, wd]
    have l2 : lookup w' a name = some b := by simp [lookup, wa, inner]
    simp [readFile, resolve_cons l1 wa (by simp [inner]), resolve_cons l2 wb (by simp [bad]),
      resolve_nil, bytesAt, wb, bad]

end Speedy.InodeFs
