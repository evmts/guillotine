import GuillotineSpec.Bytecode

/-!
# Instruction-level view of the specification's straight-line evaluator

`run` executes a list of instructions from an arbitrary stack.
`evalStraightLine_encode` proves that it agrees with the repository's byte-level
`GuillotineSpec.Bytecode.evalStraightLine` on every well-formed instruction list, so
statements about `run` are statements about that specification function.
-/

namespace RewriteCert
open GuillotineSpec

structure Instr where
  op : UInt8
  imm : List UInt8 := []
  deriving DecidableEq, Repr

def Instr.code (i : Instr) : Nat := i.op.toNat
def Instr.val (i : Instr) : Nat := Bytes.toNat i.imm.toByteArray
def Instr.bytes (i : Instr) : List UInt8 := i.op :: i.imm

/-- Exactly the immediate bytes the opcode takes: no truncated PUSH. -/
def Instr.wf (i : Instr) : Bool := i.imm.length == Bytecode.pushSize i.code

def encodeList (is : List Instr) : List UInt8 := is.flatMap Instr.bytes
def encode (is : List Instr) : Bytes := (encodeList is).toByteArray

/-- One instruction, in continuation form. `k` receives the next program counter
    and the new stack. The case analysis is the one in `Bytecode.evalStraightLine`. -/
def stepK (f : Fork) (op v pc : Nat) (stack : List Nat) (k : Nat → List Nat → Option (List Nat)) :
    Option (List Nat) :=
  if !Bytecode.isDefined f op then none
  else if op = 0x5f ∨ (0x60 ≤ op ∧ op ≤ 0x7f) then
    if stack.length ≥ 1024 then none else k (pc + 1 + Bytecode.pushSize op) (v :: stack)
  else if op = 0x50 then
    match stack with
    | _ :: rest => k (pc + 1) rest
    | [] => none
  else if 0x80 ≤ op ∧ op ≤ 0x8f then
    match stack[op - 0x80]? with
    | some v => if stack.length ≥ 1024 then none else k (pc + 1) (v :: stack)
    | none => none
  else if 0x90 ≤ op ∧ op ≤ 0x9f then
    let n := op - 0x90 + 1
    match stack, stack[n]? with
    | top :: rest, some deep => k (pc + 1) (deep :: (rest.set (n - 1) top))
    | _, _ => none
  else
    match Word256.unary? op, Word256.binary? op, Word256.ternary? op, stack with
    | some g, _, _, a :: rest => k (pc + 1) (g a :: rest)
    | _, some g, _, a :: b :: rest => k (pc + 1) (g a b :: rest)
    | _, _, some g, a :: b :: c :: rest => k (pc + 1) (g a b c :: rest)
    | _, _, _, _ => none

def step (f : Fork) (i : Instr) (s : List Nat) : Option (List Nat) :=
  stepK f i.code i.val 0 s (fun _ s => some s)

def run (f : Fork) : List Instr → List Nat → Option (List Nat)
  | [], s => some s
  | i :: is, s => (step f i s).bind (run f is)

theorem run_append (f : Fork) (is js : List Instr) (s : List Nat) :
    run f (is ++ js) s = (run f is s).bind (run f js) := by
  induction is generalizing s with
  | nil => rfl
  | cons i is ih =>
    simp only [List.cons_append, run, Option.bind_assoc]
    congr 1
    funext t
    exact ih t

/-! ### Agreement with the specification -/

/-- The defining equations of the (private) evaluator loop behind `evalStraightLine`. -/
theorem evalStraightLine_loop (f : Fork) :
    ∃ L : Bytes → Nat → Nat → List Nat → Option (List Nat),
      (∀ code, Bytecode.evalStraightLine f code = L code (code.size + 1) 0 []) ∧
      (∀ code n pc s, L code (n + 1) pc s =
        if pc ≥ code.size then some s
        else stepK f (Bytes.getZ code pc) (Bytecode.pushValue code pc) pc s (L code n)) :=
  ⟨_, fun _ => rfl, fun _ _ _ _ => rfl⟩

theorem pushSize_eq_zero {op : Nat} (h : ¬(0x60 ≤ op ∧ op ≤ 0x7f)) : Bytecode.pushSize op = 0 := by
  simp only [Bytecode.pushSize, ite_eq_right h]

theorem stepK_eq (f : Fork) (op v pc : Nat) (s : List Nat)
    (k : Nat → List Nat → Option (List Nat)) :
    stepK f op v pc s k =
      (stepK f op v 0 s (fun _ t => some t)).bind (k (pc + 1 + Bytecode.pushSize op)) := by
  unfold stepK
  split
  · rfl
  split
  · split <;> rfl
  next h =>
  have hp : Bytecode.pushSize op = 0 := pushSize_eq_zero (fun hc => h (Or.inr hc))
  rw [hp]
  split
  · split <;> rfl
  split
  · split
    · split <;> rfl
    · rfl
  split
  · dsimp only
    split <;> rfl
  · split <;> rfl

/-- Byte strings fold like the lists they come from. -/
theorem foldlM_loop_toByteArray (l pre : List UInt8) (n acc : Nat) (hn : l.length ≤ n)
    (h : (pre ++ l).toByteArray.size ≤ (pre ++ l).toByteArray.size) :
    (ByteArray.foldlM.loop (m := Id) (fun a x => pure (a * 256 + x.toNat)) (pre ++ l).toByteArray
      (pre ++ l).toByteArray.size h n pre.length acc) =
      l.foldl (fun a x => a * 256 + x.toNat) acc := by
  induction l generalizing pre n acc with
  | nil =>
    unfold ByteArray.foldlM.loop
    rw [dite_eq_right (by simp)]
    rfl
  | cons x xs ih =>
    unfold ByteArray.foldlM.loop
    rw [dite_eq_left (by simp)]
    cases n with
    | zero => simp at hn
    | succ n =>
      have hx : (pre ++ x :: xs).toByteArray[pre.length]'(by simp) = x := by
        simp [-List.toByteArray_append, List.getElem_toByteArray]
      have he : pre ++ x :: xs = (pre ++ [x]) ++ xs := by simp
      have := ih (pre ++ [x]) n (acc * 256 + x.toNat) (by simpa using hn) (Nat.le_refl _)
      simp only [hx, List.foldl_cons]
      rw [← this]
      simp

theorem toNat_toByteArray (l : List UInt8) :
    Bytes.toNat l.toByteArray = l.foldl (fun a x => a * 256 + x.toNat) 0 := by
  have h := foldlM_loop_toByteArray l [] l.toByteArray.size 0 (by simp) (Nat.le_refl _)
  simp only [List.nil_append, List.length_nil] at h
  rw [← h]
  simp [Bytes.toNat, ByteArray.foldl, ByteArray.foldlM, Id.run]

theorem foldl_bytes_lt (l : List UInt8) (acc k : Nat) (h : acc < 256 ^ k) :
    l.foldl (fun a x => a * 256 + x.toNat) acc < 256 ^ (k + l.length) := by
  induction l generalizing acc k with
  | nil => exact h
  | cons x xs ih =>
    have hx := x.toNat_lt
    have := ih (acc * 256 + x.toNat) (k + 1) (by rw [Nat.pow_succ]; omega)
    rwa [Nat.add_assoc, Nat.add_comm 1] at this

theorem pushSize_le (op : Nat) : Bytecode.pushSize op ≤ 32 := by
  unfold Bytecode.pushSize
  split <;> omega

theorem Instr.val_lt {i : Instr} (h : i.wf) : i.val < Word256.size := by
  have h1 := foldl_bytes_lt i.imm 0 0 (by decide)
  have h2 : i.imm.length ≤ 32 := by
    have := pushSize_le i.code
    simp only [wf, beq_iff_eq] at h
    omega
  rw [Instr.val, toNat_toByteArray]
  refine Nat.lt_of_lt_of_le h1 ?_
  rw [Nat.zero_add]
  exact Nat.pow_le_pow_right (n := 256) (by decide) h2

theorem getZ_append (pre : List UInt8) (x : UInt8) (xs : List UInt8) :
    Bytes.getZ (pre ++ x :: xs).toByteArray pre.length = x.toNat := by
  simp [Bytes.getZ, -List.toByteArray_append, List.getElem_toByteArray]

theorem sliceZ_append (pre mid post : List UInt8) (n : Nat) (hn : mid.length = n) :
    Bytes.sliceZ (pre ++ (mid ++ post)).toByteArray pre.length n = mid.toByteArray := by
  subst hn
  unfold Bytes.sliceZ
  rw [ite_eq_left (by simp)]
  rw [List.toByteArray_append, List.toByteArray_append]
  have h := @ByteArray.extract_append_size_add pre.toByteArray
    (mid.toByteArray ++ post.toByteArray) 0 mid.length
  simp only [List.size_toByteArray, Nat.add_zero] at h
  rw [h]
  exact ByteArray.extract_append_eq_left (by simp)

/-- The specification's byte-level evaluator is `run` on every well-formed program. -/
theorem evalStraightLine_encode (f : Fork) (is : List Instr) (h : ∀ i ∈ is, i.wf) :
    Bytecode.evalStraightLine f (encode is) = run f is [] := by
  obtain ⟨L, h0, hL⟩ := evalStraightLine_loop f
  have key : ∀ (is : List Instr) (pre : List UInt8) (n : Nat) (s : List Nat),
      (∀ i ∈ is, i.wf) → is.length < n →
      L (pre ++ encodeList is).toByteArray n pre.length s = run f is s := by
    intro is
    induction is with
    | nil =>
      intro pre n s _ hn
      obtain ⟨n, rfl⟩ : ∃ m, n = m + 1 := ⟨n - 1, by omega⟩
      rw [hL, ite_eq_left (by simp [encodeList])]
      rfl
    | cons i is ih =>
      intro pre n s hw hn
      obtain ⟨n, rfl⟩ : ∃ m, n = m + 1 := ⟨n - 1, by omega⟩
      have hi : i.imm.length = Bytecode.pushSize i.code := by
        have := hw i List.mem_cons_self
        simpa only [Instr.wf, beq_iff_eq] using this
      have hb : pre ++ encodeList (i :: is) = pre ++ i.op :: (i.imm ++ encodeList is) := by
        simp [encodeList, Instr.bytes]
      have hop : Bytes.getZ (pre ++ encodeList (i :: is)).toByteArray pre.length = i.code := by
        rw [hb]; exact getZ_append ..
      have hv : Bytecode.pushValue (pre ++ encodeList (i :: is)).toByteArray pre.length = i.val := by
        rw [Bytecode.pushValue, hop, hb]
        have h1 : pre ++ i.op :: (i.imm ++ encodeList is) =
            (pre ++ [i.op]) ++ (i.imm ++ encodeList is) := by simp
        have h2 : pre.length + 1 = (pre ++ [i.op]).length := by simp
        rw [h1, h2, sliceZ_append _ _ _ _ hi]
        rfl
      rw [hL, ite_eq_right (by simp [hb]), hop, hv, stepK_eq, run]
      congr 1
      funext t
      have h1 : pre ++ encodeList (i :: is) = (pre ++ i.bytes) ++ encodeList is := by
        simp [encodeList]
      have h2 : pre.length + 1 + Bytecode.pushSize i.code = (pre ++ i.bytes).length := by
        simp only [Instr.bytes, List.length_append, List.length_cons, hi]
        omega
      rw [h1, h2]
      exact ih _ n t (fun j hj => hw j (List.mem_cons_of_mem _ hj)) (by simpa using hn)
  rw [h0]
  refine key is [] _ [] h ?_
  have : is.length ≤ (encodeList is).length := by
    clear h key
    induction is with
    | nil => simp
    | cons i is ih =>
      simp only [encodeList, List.flatMap_cons, List.length_append, Instr.bytes, List.length_cons]
        at ih ⊢
      omega
  simp only [encode, List.size_toByteArray]
  omega

end RewriteCert
