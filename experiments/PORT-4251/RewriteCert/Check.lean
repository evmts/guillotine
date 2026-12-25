import RewriteCert.Machine
import RewriteCert.Term

/-!
# The rewrite checker and its soundness

`check f p q = true` implies that replacing `p` by `q` is safe for **every** input stack:
whenever `p` runs without a fault, `q` runs without a fault and leaves the same stack.
Stack underflow and overflow are part of the statement, not side conditions.
The converse is not claimed: `false` means "not proved", never "wrong".
-/

namespace RewriteCert
open GuillotineSpec

/-! ### Word invariants -/

theorem unary_lt {op : Nat} {g : Nat → Nat} (h : Word256.unary? op = some g) (a : Nat) :
    g a < Word256.size := by
  unfold Word256.unary? at h
  split at h <;> cases h
  · unfold Word256.iszero Word256.ofBool; split <;> decide
  · unfold Word256.not Word256.maxU Word256.size; omega
  · unfold Word256.clz Word256.size
    split <;> omega

theorem norm_lt (x : Nat) : Word256.norm x < Word256.size := Nat.mod_lt _ (by decide)

theorem ofBool_lt (b : Bool) : Word256.ofBool b < Word256.size := by cases b <;> decide

theorem abs_lt {a : Nat} (ha : a < Word256.size) : Word256.abs a < Word256.size := by
  unfold Word256.abs
  split
  · exact norm_lt _
  · exact ha

theorem or_lt {a b : Nat} (ha : a < Word256.size) (hb : b < Word256.size) :
    a ||| b < Word256.size := Nat.or_lt_two_pow ha hb

theorem maxU_sub_lt (x : Nat) : Word256.maxU - x < Word256.size := by
  unfold Word256.maxU Word256.size; omega

theorem expLoop_lt (f : Nat → Nat → Nat → Nat → Nat)
    (h0 : ∀ b e acc, f 0 b e acc = acc)
    (hs : ∀ n b e acc, f (n + 1) b e acc =
      if e = 0 then acc
      else f n (Word256.norm (b * b)) (e / 2) (if e % 2 = 1 then Word256.norm (acc * b) else acc))
    (n b e acc : Nat) (h : acc < Word256.size) : f n b e acc < Word256.size := by
  induction n generalizing b e acc with
  | zero => rwa [h0]
  | succ n ih =>
    rw [hs]
    split
    · exact h
    · apply ih
      split
      · exact norm_lt _
      · exact h

theorem exp_lt (a b : Nat) : Word256.exp a b < Word256.size :=
  expLoop_lt _ (fun _ _ _ => rfl) (fun _ _ _ _ => rfl) 256 a b 1 (by decide)

theorem binary_lt {op : Nat} {g : Nat → Nat → Nat} (h : Word256.binary? op = some g) {a b : Nat}
    (ha : a < Word256.size) (hb : b < Word256.size) : g a b < Word256.size := by
  unfold Word256.binary? at h
  split at h <;> cases h
  · exact norm_lt _
  · exact norm_lt _
  · exact norm_lt _
  · unfold Word256.div
    split
    · decide
    · exact Nat.lt_of_le_of_lt (Nat.div_le_self _ _) ha
  · unfold Word256.sdiv
    split
    · decide
    · dsimp only
      split <;> exact norm_lt _
  · unfold Word256.mod
    split
    · decide
    · exact Nat.lt_of_le_of_lt (Nat.mod_le _ _) ha
  · unfold Word256.smod
    split
    · decide
    · dsimp only
      split
      · exact norm_lt _
      · exact Nat.lt_of_le_of_lt (Nat.mod_le _ _) (abs_lt ha)
  · exact exp_lt _ _
  · unfold Word256.signextend
    split
    · exact hb
    · dsimp only
      split
      · exact or_lt hb (maxU_sub_lt _)
      · exact Nat.lt_of_le_of_lt Nat.and_le_left hb
  · exact ofBool_lt _
  · exact ofBool_lt _
  · exact ofBool_lt _
  · exact ofBool_lt _
  · exact ofBool_lt _
  · exact Nat.lt_of_le_of_lt Nat.and_le_left ha
  · exact or_lt ha hb
  · exact Nat.xor_lt_two_pow ha hb
  · unfold Word256.byte
    split
    · decide
    · exact Nat.lt_trans (Nat.mod_lt _ (by decide)) (by decide)
  · unfold Word256.shl
    split
    · decide
    · exact norm_lt _
  · unfold Word256.shr
    split
    · decide
    · rw [Nat.shiftRight_eq_div_pow]
      exact Nat.lt_of_le_of_lt (Nat.div_le_self _ _) hb
  · have hs : b >>> a < Word256.size := by
      rw [Nat.shiftRight_eq_div_pow]
      exact Nat.lt_of_le_of_lt (Nat.div_le_self _ _) hb
    unfold Word256.sar
    split
    · split <;> decide
    · split
      · exact or_lt hs (maxU_sub_lt _)
      · exact hs

theorem ternary_lt {op : Nat} {g : Nat → Nat → Nat → Nat} (h : Word256.ternary? op = some g)
    {a b c : Nat} (hc : c < Word256.size) : g a b c < Word256.size := by
  unfold Word256.ternary? at h
  split at h <;> cases h
  · unfold Word256.addmod
    split
    · decide
    · exact Nat.lt_trans (Nat.mod_lt _ (by omega)) hc
  · unfold Word256.mulmod
    split
    · decide
    · exact Nat.lt_trans (Nat.mod_lt _ (by omega)) hc

/-- Every stack item is a 256-bit word. -/
def Words (s : List Nat) : Prop := ∀ v ∈ s, v < Word256.size

/-! ### Symbolic execution -/

def symStep (f : Fork) (i : Instr) (s : List Term) : Option (List Term) :=
  let op := i.code
  if !Bytecode.isDefined f op then none
  else if op = 0x5f ∨ (0x60 ≤ op ∧ op ≤ 0x7f) then some (.lit i.val :: s)
  else if op = 0x50 then
    match s with
    | _ :: rest => some rest
    | [] => none
  else if 0x80 ≤ op ∧ op ≤ 0x8f then
    match s[op - 0x80]? with
    | some v => some (v :: s)
    | none => none
  else if 0x90 ≤ op ∧ op ≤ 0x9f then
    match s, s[op - 0x90 + 1]? with
    | top :: rest, some deep => some (deep :: rest.set (op - 0x90) top)
    | _, _ => none
  else
    match Word256.unary? op, Word256.binary? op, Word256.ternary? op, s with
    | some _, _, _, a :: rest => some (mkUn op a :: rest)
    | _, some _, _, a :: b :: rest => some (mkBin op a b :: rest)
    | _, _, some _, a :: b :: c :: rest => some (mkTern op a b c :: rest)
    | _, _, _, _ => none

/-- Fuel left after visiting every node of a term, `none` when it runs out. -/
def spend : Term → Nat → Option Nat
  | _, 0 => none
  | .var _, n + 1 => some n
  | .lit _, n + 1 => some n
  | .un _ a, n + 1 => spend a n
  | .opq a, n + 1 => spend a n
  | .bin _ a b, n + 1 => (spend a n).bind (spend b)
  | .tern _ a b c, n + 1 => ((spend a n).bind (spend b)).bind (spend c)

/-- Code that keeps reusing its own results denotes exponentially large terms. The checker
    gives up on a stack item above this many nodes instead of running for hours. -/
def termLimit : Nat := 4096

def small : List Term → Bool
  | t :: _ => (spend t termLimit).isSome
  | [] => true

def symRun (f : Fork) : List Instr → List Term → Option (List Term)
  | [], s => some s
  | i :: is, s => (symStep f i s).bind fun t => if small t then symRun f is t else none

def Term.val (env : Nat → W) (t : Term) : Nat := (t.eval env).toNat

theorem val_un {env : Nat → W} {op : Nat} {g : Nat → Nat} (h : Word256.unary? op = some g)
    (a : Term) : (mkUn op a).val env = g (a.val env) := by
  rw [Term.val, eval_mkUn, evUn, h]
  exact Nat.mod_eq_of_lt (unary_lt h _)

theorem val_bin {env : Nat → W} {op : Nat} {g : Nat → Nat → Nat} (h : Word256.binary? op = some g)
    (a b : Term) : (mkBin op a b).val env = g (a.val env) (b.val env) := by
  rw [Term.val, eval_mkBin, evBin, h]
  exact Nat.mod_eq_of_lt (binary_lt h (a.eval env).isLt (b.eval env).isLt)

theorem val_tern {env : Nat → W} {op : Nat} {g : Nat → Nat → Nat → Nat}
    (h : Word256.ternary? op = some g) (a b c : Term) :
    (mkTern op a b c).val env = g (a.val env) (b.val env) (c.val env) := by
  rw [Term.val, eval_mkTern, evTern, h]
  exact Nat.mod_eq_of_lt (ternary_lt h (c.eval env).isLt)

/-- Concrete stack denoted by a symbolic stack on top of untouched items. -/
def conc (env : Nat → W) (ts : List Term) (rest : List Nat) : List Nat :=
  ts.map (Term.val env) ++ rest

theorem conc_cons (env : Nat → W) (t : Term) (ts : List Term) (rest : List Nat) :
    conc env (t :: ts) rest = t.val env :: conc env ts rest := rfl

theorem eq_none_of {α : Type} {x : Option α} (h : ∀ v, x = some v → False) : x = none := by
  cases x with
  | none => rfl
  | some v => exact (h v rfl).elim

theorem symStep_sound {f : Fork} {i : Instr} (hi : i.wf) {ts us : List Term}
    (h : symStep f i ts = some us) (env : Nat → W) (rest r : List Nat)
    (hr : step f i (conc env ts rest) = some r) : r = conc env us rest := by
  have hv : (Term.lit i.val).val env = i.val := Nat.mod_eq_of_lt (Instr.val_lt hi)
  unfold step stepK at hr
  unfold symStep at h
  dsimp only at h
  split at h
  · cases h
  next hd =>
  rw [ite_eq_right hd] at hr
  split at h
  · next hp =>
    rw [ite_eq_left hp] at hr
    cases h
    split at hr
    · cases hr
    · cases hr
      simp only [conc, List.map_cons, hv, List.cons_append]
  next hp =>
  rw [ite_eq_right hp] at hr
  split at h
  · next hpop =>
    rw [ite_eq_left hpop] at hr
    split at h
    · cases h; cases hr; rfl
    · cases h
  next hpop =>
  rw [ite_eq_right hpop] at hr
  split at h
  · next hdup =>
    rw [ite_eq_left hdup] at hr
    split at h
    · next v hget =>
      cases h
      have : (conc env ts rest)[i.code - 0x80]? = some (v.val env) := by
        have hlt := (List.getElem?_eq_some_iff.mp hget).1
        rw [conc, List.getElem?_append_left (by simpa using hlt), List.getElem?_map, hget]
        rfl
      rw [this] at hr
      dsimp only at hr
      split at hr
      · cases hr
      · cases hr; rfl
    · cases h
  next hdup =>
  rw [ite_eq_right hdup] at hr
  split at h
  · next hswap =>
    rw [ite_eq_left hswap] at hr
    split at h
    · next top tl deep hget =>
      cases h
      have hlt := (List.getElem?_eq_some_iff.mp hget).1
      have : (conc env (top :: tl) rest)[i.code - 0x90 + 1]? = some (deep.val env) := by
        rw [conc, List.getElem?_append_left (by simpa using hlt), List.getElem?_map, hget]
        rfl
      dsimp only at hr
      rw [this] at hr
      simp only [conc, List.map_cons, List.cons_append, Nat.add_sub_cancel] at hr ⊢
      cases hr
      rw [List.map_set, List.set_append_left _ _ (by simpa using hlt)]
    · cases h
  next hswap =>
  rw [ite_eq_right hswap] at hr
  split at h
  · next g a tl hg =>
    cases h
    rw [hg, conc_cons] at hr
    cases hr
    rw [conc_cons, val_un hg]
  · next g a b tl hg hu =>
    cases h
    rw [hg, eq_none_of hu, conc_cons, conc_cons] at hr
    cases hr
    rw [conc_cons, val_bin hg]
  · next g a b c tl hg hu hb =>
    cases h
    rw [hg, eq_none_of hu, eq_none_of hb, conc_cons, conc_cons, conc_cons] at hr
    cases hr
    rw [conc_cons, val_tern hg]
  · cases h

theorem step_words {f : Fork} {i : Instr} (hi : i.wf) {s r : List Nat} (hs : Words s)
    (h : step f i s = some r) : Words r := by
  unfold step stepK at h
  split at h
  · cases h
  split at h
  · split at h
    · cases h
    · cases h
      exact List.forall_mem_cons.mpr ⟨Instr.val_lt hi, hs⟩
  split at h
  · split at h
    · cases h; exact fun v hv => hs v (List.mem_cons_of_mem _ hv)
    · cases h
  split at h
  · split at h
    · next v hv =>
      split at h
      · cases h
      · cases h
        exact List.forall_mem_cons.mpr ⟨hs v (List.mem_of_getElem? hv), hs⟩
    · cases h
  split at h
  · dsimp only at h
    split at h
    · next top tl deep hv =>
      cases h
      refine List.forall_mem_cons.mpr ⟨hs deep (List.mem_of_getElem? hv), fun v hm => ?_⟩
      rcases List.mem_or_eq_of_mem_set hm with hm | rfl
      · exact hs v (List.mem_cons_of_mem _ hm)
      · exact hs _ List.mem_cons_self
    · cases h
  split at h
  · next g a tl hg =>
    cases h
    obtain ⟨_, h1⟩ := List.forall_mem_cons.mp hs
    exact List.forall_mem_cons.mpr ⟨unary_lt hg _, h1⟩
  · next g a b tl hg _ =>
    cases h
    obtain ⟨ha, h1⟩ := List.forall_mem_cons.mp hs
    obtain ⟨hb, h2⟩ := List.forall_mem_cons.mp h1
    exact List.forall_mem_cons.mpr ⟨binary_lt hg ha hb, h2⟩
  · next g a b c tl hg _ _ =>
    cases h
    obtain ⟨_, h1⟩ := List.forall_mem_cons.mp hs
    obtain ⟨_, h2⟩ := List.forall_mem_cons.mp h1
    obtain ⟨hc, h3⟩ := List.forall_mem_cons.mp h2
    exact List.forall_mem_cons.mpr ⟨ternary_lt hg hc, h3⟩
  · cases h

theorem run_words {f : Fork} {is : List Instr} (hi : ∀ i ∈ is, i.wf) {s r : List Nat}
    (hs : Words s) (h : run f is s = some r) : Words r := by
  induction is generalizing s with
  | nil => cases h; exact hs
  | cons i is ih =>
    simp only [run, Option.bind_eq_some_iff] at h
    obtain ⟨t, h1, h2⟩ := h
    exact ih (fun j hj => hi j (List.mem_cons_of_mem _ hj))
      (step_words (hi i List.mem_cons_self) hs h1) h2

theorem symRun_sound {f : Fork} {is : List Instr} (hi : ∀ i ∈ is, i.wf) {ts us : List Term}
    (h : symRun f is ts = some us) (env : Nat → W) (rest r : List Nat)
    (hr : run f is (conc env ts rest) = some r) : r = conc env us rest := by
  induction is generalizing ts with
  | nil => cases h; cases hr; rfl
  | cons i is ih =>
    simp only [run, symRun, Option.bind_eq_some_iff] at h hr
    obtain ⟨t, h1, h2⟩ := h
    obtain ⟨t', h1', h2'⟩ := hr
    split at h2
    case isFalse => cases h2
    have := symStep_sound (hi i List.mem_cons_self) h1 env rest t' h1'
    subst this
    exact ih (fun j hj => hi j (List.mem_cons_of_mem _ hj)) h2 h2'

/-! ### Stack bounds: exactly which input depths run without a fault -/

/-- `(items required, items removed, items added)`; `none` for unsupported opcodes. -/
def effect (f : Fork) (op : Nat) : Option (Nat × Nat × Nat) :=
  if !Bytecode.isDefined f op then none
  else if op = 0x5f ∨ (0x60 ≤ op ∧ op ≤ 0x7f) then some (0, 0, 1)
  else if op = 0x50 then some (1, 1, 0)
  else if 0x80 ≤ op ∧ op ≤ 0x8f then some (op - 0x80 + 1, 0, 1)
  else if 0x90 ≤ op ∧ op ≤ 0x9f then some (op - 0x90 + 2, 0, 0)
  else if (Word256.unary? op).isSome then some (1, 1, 1)
  else if (Word256.binary? op).isSome then some (2, 2, 1)
  else if (Word256.ternary? op).isSome then some (3, 3, 1)
  else none

/-- Stack height after one instruction, `none` when it faults. -/
def heightStep (f : Fork) (op n : Nat) : Option Nat :=
  match effect f op with
  | some (need, pop, push) =>
    if need ≤ n ∧ (push ≤ pop ∨ n < 1024) then some (n - pop + push) else none
  | none => none

theorem step_length (f : Fork) (i : Instr) (s : List Nat) :
    (step f i s).map List.length = heightStep f i.code s.length := by
  unfold step stepK heightStep effect
  split
  · rfl
  split
  · by_cases h : s.length < 1024
    · simp [h, Nat.not_le.mpr h]
    · simp [h, Nat.not_lt.mp h]
  split
  · cases s <;> simp
  split
  · by_cases h1 : i.code - 0x80 < s.length
    · by_cases h : s.length < 1024
      · simp [h1, h, Nat.not_le.mpr h, Nat.succ_le_of_lt h1]
      · simp [h1, h, Nat.not_lt.mp h]
    · have h2 : ¬(i.code - 0x80 + 1 ≤ s.length) := by omega
      simp [List.getElem?_eq_none (Nat.not_lt.mp h1), h2]
  split
  · cases s with
    | nil => simp
    | cons top tl =>
      by_cases h1 : i.code - 0x90 < tl.length
      · have h2 : i.code - 0x90 + 2 ≤ tl.length + 1 := by omega
        simp [h1, h2]
      · have h2 : ¬(i.code - 0x90 + 2 ≤ tl.length + 1) := by omega
        simp [List.getElem?_eq_none (Nat.not_lt.mp h1), h2]
  cases hu : Word256.unary? i.code with
  | some g => cases s <;> simp
  | none =>
    cases hb : Word256.binary? i.code with
    | some g => rcases s with _ | ⟨a, _ | ⟨b, tl⟩⟩ <;> simp
    | none =>
      cases ht : Word256.ternary? i.code with
      | some g => rcases s with _ | ⟨a, _ | ⟨b, _ | ⟨c, tl⟩⟩⟩ <;> simp
      | none => simp

/-- Input depths `[lo, hi]` for which the program runs without a stack fault. -/
def bounds (f : Fork) : List Instr → Option (Int × Int)
  | [] => some (0, 1024)
  | i :: is =>
    match effect f i.code, bounds f is with
    | some (need, pop, push), some (lo, hi) =>
      some (max (need : Int) (lo + pop - push),
        min (if push ≤ pop then 1024 else 1023) (hi + pop - push))
    | _, _ => none

theorem effect_pop_le {f : Fork} {op need pop push : Nat} (h : effect f op = some (need, pop, push)) :
    pop ≤ need ∧ push ≤ 1 ∧ (push ≤ pop ∨ push = pop + 1) := by
  unfold effect at h
  repeat' split at h
  all_goals cases h
  all_goals omega

theorem run_isSome_iff (f : Fork) (is : List Instr) (s : List Nat) (hs : s.length ≤ 1024) :
    (run f is s).isSome ↔
      ∃ lo hi, bounds f is = some (lo, hi) ∧ lo ≤ s.length ∧ (s.length : Int) ≤ hi := by
  induction is generalizing s with
  | nil =>
    simp only [run, bounds, Option.isSome_some, Option.some.injEq, Prod.mk.injEq, true_iff]
    exact ⟨0, 1024, ⟨rfl, rfl⟩, by omega, by omega⟩
  | cons i is ih =>
    have hlen := step_length f i s
    unfold heightStep at hlen
    simp only [run, bounds]
    cases he : effect f i.code with
    | none =>
      rw [he] at hlen
      simp only [Option.map_eq_none_iff] at hlen
      simp [hlen]
    | some e =>
      obtain ⟨need, pop, push⟩ := e
      have hp := effect_pop_le he
      rw [he] at hlen
      dsimp only at hlen
      split at hlen
      · next hok =>
        rw [Option.map_eq_some_iff] at hlen
        obtain ⟨t, ht, htl⟩ := hlen
        rw [ht, Option.bind_some, ih t (by omega)]
        cases bounds f is with
        | none => simp
        | some b =>
          obtain ⟨lo, hi⟩ := b
          simp only [Option.some.injEq, Prod.mk.injEq]
          constructor
          · rintro ⟨_, _, ⟨rfl, rfl⟩, h1, h2⟩
            refine ⟨_, _, ⟨rfl, rfl⟩, ?_, ?_⟩
            · omega
            · split <;> omega
          · rintro ⟨_, _, ⟨rfl, rfl⟩, h1, h2⟩
            refine ⟨_, _, ⟨rfl, rfl⟩, ?_, ?_⟩
            · omega
            · split at h2 <;> omega
      · next hbad =>
        rw [Option.map_eq_none_iff] at hlen
        rw [hlen]
        cases bounds f is with
        | none => simp
        | some b =>
          obtain ⟨lo, hi⟩ := b
          simp only [Option.bind_none, Option.isSome_none, Bool.false_eq_true, Option.some.injEq,
            Prod.mk.injEq, false_iff]
          rintro ⟨_, _, ⟨rfl, rfl⟩, h1, h2⟩
          split at h2 <;> omega

/-! ### The checker -/

def inputs (n : Nat) : List Term := (List.range n).map .var

/-- Decide (soundly, not completely) that `q` may replace `p`. -/
def check (f : Fork) (p q : List Instr) : Bool :=
  p.all Instr.wf && q.all Instr.wf &&
  match bounds f p, bounds f q with
  | some (lo, hi), some (lo', hi') =>
    decide (lo' ≤ lo) && decide (hi ≤ hi') &&
    match symRun f p (inputs lo.toNat), symRun f q (inputs lo.toNat) with
    | some out, some out' => out == out'
    | _, _ => false
  | _, _ => false

/-- `q` may replace `p`: on every stack of words on which `p` runs, `q` runs too and
    leaves the same stack. -/
def Refines (f : Fork) (p q : List Instr) : Prop :=
  ∀ s r : List Nat, Words s → s.length ≤ 1024 → run f p s = some r → run f q s = some r

theorem conc_inputs (s : List Nat) (hs : Words s) (n : Nat) (hn : n ≤ s.length) :
    conc (fun i => BitVec.ofNat 256 (s.getD i 0)) (inputs n) (s.drop n) = s := by
  have h : (inputs n).map (Term.val fun i => BitVec.ofNat 256 (s.getD i 0)) = s.take n := by
    apply List.ext_getElem
    · simp [inputs, Nat.min_eq_left hn]
    · intro i h1 h2
      have hi : i < s.length := by
        simp only [List.length_take] at h2
        omega
      have hw : s[i] < 2 ^ 256 := hs _ (List.getElem_mem hi)
      simp only [inputs, List.map_map, List.getElem_map, List.getElem_range, Function.comp,
        Term.val, Term.eval, List.getElem_take, BitVec.toNat_ofNat]
      rw [List.getD_eq_getElem?_getD, List.getElem?_eq_getElem hi, Option.getD_some,
        Nat.mod_eq_of_lt hw]
  rw [conc, h, List.take_append_drop]

/-- **Soundness.** An accepted rewrite is safe on every input stack. -/
theorem check_sound {f : Fork} {p q : List Instr} (h : check f p q = true) : Refines f p q := by
  intro s r hs hlen hr
  unfold check at h
  rw [Bool.and_eq_true, Bool.and_eq_true] at h
  obtain ⟨⟨hp, hq⟩, h⟩ := h
  rw [List.all_eq_true] at hp hq
  obtain ⟨lo, hi, hb, h1, h2⟩ := (run_isSome_iff f p s hlen).mp (by rw [hr]; rfl)
  rw [hb] at h
  split at h
  · next lo₁ hi₁ lo' hi' he hb' =>
    cases he
    rw [Bool.and_eq_true, Bool.and_eq_true, decide_eq_true_eq, decide_eq_true_eq] at h
    obtain ⟨⟨hlo, hhi⟩, h⟩ := h
    split at h
    · next out out' ho ho' =>
      have heq : out = out' := beq_iff_eq.mp h
      subst heq
      obtain ⟨r', hr'⟩ := Option.isSome_iff_exists.mp
        ((run_isSome_iff f q s hlen).mpr ⟨lo', hi', hb', by omega, by omega⟩)
      have hs' := conc_inputs s hs lo.toNat (by omega)
      rw [← hs'] at hr hr'
      have e1 := symRun_sound hp ho _ _ _ hr
      have e2 := symRun_sound hq ho' _ _ _ hr'
      rw [hs'] at hr'
      rw [hr', e1, e2]
    · cases h
  · cases h

/-! ### Rewriting inside a larger program -/

theorem run_length_le {f : Fork} {is : List Instr} {s r : List Nat} (hs : s.length ≤ 1024)
    (h : run f is s = some r) : r.length ≤ 1024 := by
  induction is generalizing s with
  | nil => cases h; exact hs
  | cons i is ih =>
    simp only [run, Option.bind_eq_some_iff] at h
    obtain ⟨t, h1, h2⟩ := h
    refine ih ?_ h2
    have hl := step_length f i s
    rw [h1] at hl
    unfold heightStep at hl
    split at hl
    · next need pop push he =>
      have := effect_pop_le he
      split at hl
      · simp only [Option.map_some, Option.some.injEq] at hl
        omega
      · cases hl
    · cases hl

/-- **In context, on bytes.** Splicing an accepted rewrite into any surrounding
    straight-line program preserves the result of the repository's specification
    function `GuillotineSpec.Bytecode.evalStraightLine`. -/
theorem check_sound_in_context {f : Fork} {p q : List Instr} (h : check f p q = true)
    (pre post : List Instr) (hpre : ∀ i ∈ pre, i.wf) (hpost : ∀ i ∈ post, i.wf) (r : List Nat)
    (hr : Bytecode.evalStraightLine f (encode (pre ++ p ++ post)) = some r) :
    Bytecode.evalStraightLine f (encode (pre ++ q ++ post)) = some r := by
  have hwf : (∀ i ∈ p, i.wf) ∧ (∀ i ∈ q, i.wf) := by
    unfold check at h
    rw [Bool.and_eq_true, Bool.and_eq_true, List.all_eq_true, List.all_eq_true] at h
    exact h.1
  have hall : ∀ m : List Instr, (∀ i ∈ m, i.wf) → ∀ i ∈ pre ++ m ++ post, i.wf := by
    intro m hm i hi
    simp only [List.mem_append] at hi
    rcases hi with (hi | hi) | hi
    · exact hpre i hi
    · exact hm i hi
    · exact hpost i hi
  rw [evalStraightLine_encode f _ (hall p hwf.1)] at hr
  rw [evalStraightLine_encode f _ (hall q hwf.2)]
  rw [run_append, run_append] at hr ⊢
  simp only [Option.bind_eq_some_iff] at hr ⊢
  obtain ⟨b, ⟨a, ha, hb⟩, hc⟩ := hr
  have hn : Words [] := fun _ hv => (List.not_mem_nil hv).elim
  exact ⟨b, ⟨a, ha, check_sound h a b (run_words hpre hn ha)
    (run_length_le (Nat.zero_le _) ha) hb⟩, hc⟩

/-! ### Byte-level entry point -/

/-- Split code into instructions; `none` when the last PUSH is truncated, because a
    truncated PUSH would swallow whatever code follows it. -/
def decode : Nat → List UInt8 → Option (List Instr)
  | _, [] => some []
  | 0, _ => none
  | n + 1, op :: rest =>
    let k := Bytecode.pushSize op.toNat
    if rest.length < k then none
    else (decode n (rest.drop k)).map ({ op := op, imm := rest.take k } :: ·)

/-- Decide whether bytes `b` may replace bytes `a`. The decoder is not trusted: its
    result is encoded again and compared with the input. -/
def certify (f : Fork) (a b : List UInt8) : Bool :=
  match decode a.length a, decode b.length b with
  | some p, some q => encodeList p == a && encodeList q == b && check f p q
  | _, _ => false

theorem encode_append (is js : List Instr) : encode (is ++ js) = encode is ++ encode js := by
  simp [encode, encodeList]

/-- **Byte-level soundness**, the statement a certificate gives its user. -/
theorem certify_sound {f : Fork} {a b : List UInt8} (h : certify f a b = true)
    (pre post : List Instr) (hpre : ∀ i ∈ pre, i.wf) (hpost : ∀ i ∈ post, i.wf) (r : List Nat)
    (hr : Bytecode.evalStraightLine f (encode pre ++ a.toByteArray ++ encode post) = some r) :
    Bytecode.evalStraightLine f (encode pre ++ b.toByteArray ++ encode post) = some r := by
  unfold certify at h
  split at h
  · next p q _ _ =>
    rw [Bool.and_eq_true, Bool.and_eq_true, beq_iff_eq, beq_iff_eq] at h
    obtain ⟨⟨rfl, rfl⟩, h⟩ := h
    have := check_sound_in_context h pre post hpre hpost r
    rw [encode_append, encode_append, encode_append, encode_append] at this
    exact this hr
  · cases h

/-- Sum of the specification's static gas. EXP has a dynamic part that is not included. -/
def staticGas (f : Fork) (is : List Instr) : Nat :=
  (is.map fun i => Bytecode.staticGas f i.code).sum

end RewriteCert
