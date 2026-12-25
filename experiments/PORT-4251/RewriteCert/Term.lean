import GuillotineSpec.Word256

/-!
# Symbolic EVM words and a proved normaliser

`Term` denotes a 256-bit word as a function of the unknown input stack. The `mk*`
functions rewrite a term into a canonical form; every one is proved to preserve the
denotation, whose operators are `GuillotineSpec.Word256.{unary?,binary?,ternary?}`
themselves. Orderings used for canonicalisation carry no proof obligations: a bad order
can only make the checker answer "unknown", never make it accept a wrong rewrite.
-/

namespace RewriteCert
open GuillotineSpec

abbrev W := BitVec 256

inductive Term where
  | var (i : Nat)
  | lit (n : Nat)
  | un (op : Nat) (a : Term)
  | bin (op : Nat) (a b : Term)
  | tern (op : Nat) (a b c : Term)
  /-- Same value as `a`, but never expanded by the polynomial normaliser. -/
  | opq (a : Term)
  deriving DecidableEq, Repr, Inhabited

/-! ### Denotation -/

def evUn (op : Nat) (x : W) : W :=
  match Word256.unary? op with
  | some g => BitVec.ofNat 256 (g x.toNat)
  | none => 0#256

def evBin (op : Nat) (x y : W) : W :=
  match Word256.binary? op with
  | some g => BitVec.ofNat 256 (g x.toNat y.toNat)
  | none => 0#256

def evTern (op : Nat) (x y z : W) : W :=
  match Word256.ternary? op with
  | some g => BitVec.ofNat 256 (g x.toNat y.toNat z.toNat)
  | none => 0#256

def Term.eval (env : Nat → W) : Term → W
  | .var i => env i
  | .lit n => BitVec.ofNat 256 n
  | .un op a => evUn op (a.eval env)
  | .bin op a b => evBin op (a.eval env) (b.eval env)
  | .tern op a b c => evTern op (a.eval env) (b.eval env) (c.eval env)
  | .opq a => a.eval env

/-! ### Specification operators as `BitVec` operators -/

theorem size_eq : Word256.size = 2 ^ 256 := rfl

theorem evBin_add (x y : W) : evBin 0x01 x y = x + y := by
  apply BitVec.eq_of_toNat_eq
  simp [evBin, Word256.binary?, Word256.add, Word256.norm, Word256.size]

theorem evBin_mul (x y : W) : evBin 0x02 x y = x * y := by
  apply BitVec.eq_of_toNat_eq
  simp [evBin, Word256.binary?, Word256.mul, Word256.norm, Word256.size]

theorem evBin_sub (x y : W) : evBin 0x03 x y = x - y := by
  apply BitVec.eq_of_toNat_eq
  have := y.isLt
  simp only [evBin, Word256.binary?, Word256.sub, Word256.norm, Word256.size, BitVec.toNat_ofNat,
    BitVec.toNat_sub]
  omega

theorem evBin_and (x y : W) : evBin 0x16 x y = x &&& y := by
  apply BitVec.eq_of_toNat_eq
  simp only [evBin, Word256.binary?, Word256.and, BitVec.toNat_ofNat, BitVec.toNat_and]
  exact Nat.mod_eq_of_lt (Nat.and_lt_two_pow _ y.isLt)

theorem evBin_or (x y : W) : evBin 0x17 x y = x ||| y := by
  apply BitVec.eq_of_toNat_eq
  simp only [evBin, Word256.binary?, Word256.or, BitVec.toNat_ofNat, BitVec.toNat_or]
  exact Nat.mod_eq_of_lt (Nat.or_lt_two_pow x.isLt y.isLt)

theorem evBin_xor (x y : W) : evBin 0x18 x y = x ^^^ y := by
  apply BitVec.eq_of_toNat_eq
  simp only [evBin, Word256.binary?, Word256.xor, BitVec.toNat_ofNat, BitVec.toNat_xor]
  exact Nat.mod_eq_of_lt (Nat.xor_lt_two_pow x.isLt y.isLt)

theorem evUn_not (x : W) : evUn 0x19 x = ~~~x := by
  apply BitVec.eq_of_toNat_eq
  have := x.isLt
  simp only [evUn, Word256.unary?, Word256.not, Word256.maxU, Word256.norm, Word256.size,
    BitVec.toNat_ofNat, BitVec.toNat_not]
  omega

theorem evUn_iszero (x : W) : evUn 0x15 x = if x = 0#256 then 1#256 else 0#256 := by
  have h : (x.toNat == 0) = decide (x = 0#256) := by
    rw [Bool.eq_iff_iff]
    simp [BitVec.toNat_eq]
  simp only [evUn, Word256.unary?, Word256.iszero, Word256.ofBool, h]
  by_cases hx : x = 0#256 <;> simp [hx]

theorem evBin_eq (x y : W) : evBin 0x14 x y = if x = y then 1#256 else 0#256 := by
  have h : (x.toNat == y.toNat) = decide (x = y) := by
    rw [Bool.eq_iff_iff]
    simp [BitVec.toNat_eq]
  simp only [evBin, Word256.binary?, Word256.eq, Word256.ofBool, h]
  by_cases hx : x = y <;> simp [hx]

theorem evBin_lt (x y : W) : evBin 0x10 x y = if x.toNat < y.toNat then 1#256 else 0#256 := by
  simp only [evBin, Word256.binary?, Word256.lt, Word256.ofBool]
  by_cases hx : x.toNat < y.toNat <;> simp [hx]

theorem evBin_gt (x y : W) : evBin 0x11 x y = evBin 0x10 y x := rfl

theorem evBin_sgt (x y : W) : evBin 0x13 x y = evBin 0x12 y x := rfl

theorem evBin_slt_self (x : W) : evBin 0x12 x x = 0#256 := by
  simp [evBin, Word256.binary?, Word256.slt, Word256.ofBool]

theorem evBin_shl (s x : W) :
    evBin 0x1b s x = if s.toNat ≥ 256 then 0#256 else x * BitVec.ofNat 256 (2 ^ s.toNat) := by
  apply BitVec.eq_of_toNat_eq
  simp only [evBin, Word256.binary?, Word256.shl, Word256.norm, Word256.size, Nat.shiftLeft_eq]
  split <;> simp

theorem evBin_shr (s x : W) :
    evBin 0x1c s x = if s.toNat ≥ 256 then 0#256 else BitVec.ofNat 256 (x.toNat / 2 ^ s.toNat) := by
  simp only [evBin, Word256.binary?, Word256.shr, Nat.shiftRight_eq_div_pow]
  split <;> rfl

theorem evBin_div (x y : W) : evBin 0x04 x y = BitVec.ofNat 256 (x.toNat / y.toNat) := by
  simp only [evBin, Word256.binary?, Word256.div]
  split
  · next h => simp [h]
  · rfl

theorem evBin_mod (x y : W) :
    evBin 0x06 x y = if y.toNat = 0 then 0#256 else BitVec.ofNat 256 (x.toNat % y.toNat) := by
  simp only [evBin, Word256.binary?, Word256.mod]
  split <;> rfl

/-! ### Known width: an upper bound on the bit length of a term -/

def width : Term → Nat
  | .lit n => if n = 0 then 0 else Nat.log2 n + 1
  | .un 0x15 _ => 1
  | .bin 0x10 _ _ => 1
  | .bin 0x12 _ _ => 1
  | .bin 0x16 a b => min (width a) (width b)
  | .bin 0x17 a b => max (width a) (width b)
  | .bin 0x18 a b => max (width a) (width b)
  | .bin 0x1c (.lit k) _ => if k < 256 then 256 - k else 256
  | _ => 256

theorem ite_one_lt (p : Prop) [Decidable p] : (if p then 1#256 else 0#256).toNat < 2 ^ 1 := by
  split <;> decide

theorem width_sound (env : Nat → W) (t : Term) : (t.eval env).toNat < 2 ^ width t := by
  fun_induction width t with
  | case1 => simp [Term.eval]
  | case2 n h =>
    simp only [Term.eval, BitVec.toNat_ofNat]
    exact Nat.lt_of_le_of_lt (Nat.mod_le _ _) Nat.lt_log2_self
  | case3 a => simpa only [Term.eval, evUn_iszero] using ite_one_lt _
  | case4 a b => simpa only [Term.eval, evBin_lt] using ite_one_lt _
  | case5 a b =>
    simp only [Term.eval, evBin, Word256.binary?, Word256.slt, Word256.ofBool]
    split <;> decide
  | case6 a b iha ihb =>
    simp only [Term.eval, evBin_and, BitVec.toNat_and]
    rcases Nat.le_total (width a) (width b) with h | h
    · rw [Nat.min_eq_left h]
      exact Nat.lt_of_le_of_lt Nat.and_le_left iha
    · rw [Nat.min_eq_right h]
      exact Nat.lt_of_le_of_lt Nat.and_le_right ihb
  | case7 a b iha ihb =>
    simp only [Term.eval, evBin_or, BitVec.toNat_or]
    exact Nat.or_lt_two_pow
      (Nat.lt_of_lt_of_le iha (Nat.pow_le_pow_right (by decide) (Nat.le_max_left _ _)))
      (Nat.lt_of_lt_of_le ihb (Nat.pow_le_pow_right (by decide) (Nat.le_max_right _ _)))
  | case8 a b iha ihb =>
    simp only [Term.eval, evBin_xor, BitVec.toNat_xor]
    exact Nat.xor_lt_two_pow
      (Nat.lt_of_lt_of_le iha (Nat.pow_le_pow_right (by decide) (Nat.le_max_left _ _)))
      (Nat.lt_of_lt_of_le ihb (Nat.pow_le_pow_right (by decide) (Nat.le_max_right _ _)))
  | case9 k b hk =>
    simp only [Term.eval, evBin_shr, BitVec.toNat_ofNat]
    have hb := (b.eval env).isLt
    have h2 : k % 2 ^ 256 = k := Nat.mod_eq_of_lt (by omega)
    rw [h2, ite_eq_right (by omega), BitVec.toNat_ofNat]
    refine Nat.lt_of_le_of_lt (Nat.mod_le _ _) (Nat.div_lt_of_lt_mul ?_)
    rwa [← Nat.pow_add, show k + (256 - k) = 256 by omega]
  | case10 => exact (Term.eval env _).isLt
  | case11 => exact (Term.eval env _).isLt

/-! ### Polynomials over `Z / 2^256` -/

def Term.lt : Term → Term → Bool
  | .var i, .var j => i < j
  | .var _, _ => true
  | _, .var _ => false
  | .lit i, .lit j => i < j
  | .lit _, _ => true
  | _, .lit _ => false
  | .un o a, .un p b => o < p || (o == p && a.lt b)
  | .un _ _, _ => true
  | _, .un _ _ => false
  | .bin o a b, .bin p c d => o < p || (o == p && (a.lt c || (a == c && b.lt d)))
  | .bin _ _ _, _ => true
  | _, .bin _ _ _ => false
  | .tern o a b c, .tern p d e f =>
    o < p || (o == p && (a.lt d || (a == d && (b.lt e || (b == e && c.lt f)))))
  | .tern _ _ _ _, _ => true
  | _, .tern _ _ _ _ => false
  | .opq a, .opq b => a.lt b

abbrev Mono := List Term

def Mono.lt : Mono → Mono → Bool
  | [], [] => false
  | [], _ => true
  | _, [] => false
  | a :: as, b :: bs => a.lt b || (a == b && Mono.lt as bs)

/-- Sum of `coefficient * product of atoms`. -/
abbrev Poly := List (Nat × Mono)

def evMono (env : Nat → W) : Mono → W
  | [] => 1#256
  | t :: ts => t.eval env * evMono env ts

def evPoly (env : Nat → W) : Poly → W
  | [] => 0#256
  | (c, m) :: p => BitVec.ofNat 256 c * evMono env m + evPoly env p

def insAtom (t : Term) : Mono → Mono
  | [] => [t]
  | u :: us => if t.lt u then t :: u :: us else u :: insAtom t us

def monoMul (a b : Mono) : Mono := a.foldr insAtom b

def addMono (c : Nat) (m : Mono) : Poly → Poly
  | [] => if c % 2 ^ 256 = 0 then [] else [(c % 2 ^ 256, m)]
  | (d, n) :: p =>
    if m = n then
      if (c + d) % 2 ^ 256 = 0 then p else ((c + d) % 2 ^ 256, n) :: p
    else if m.lt n then (c, m) :: (d, n) :: p
    else (d, n) :: addMono c m p

def polyAdd (p q : Poly) : Poly := p.foldr (fun x acc => addMono x.1 x.2 acc) q

def polyScale (c : Nat) (m : Mono) (p : Poly) : Poly :=
  p.foldr (fun x acc => addMono (c * x.1 % 2 ^ 256) (monoMul m x.2) acc) []

def polyMul (p q : Poly) : Poly := p.foldr (fun x acc => polyAdd (polyScale x.1 x.2 q) acc) []

theorem evMono_insAtom (env : Nat → W) (t : Term) (m : Mono) :
    evMono env (insAtom t m) = t.eval env * evMono env m := by
  induction m with
  | nil => rfl
  | cons u us ih =>
    simp only [insAtom]
    split
    · rfl
    · simp only [evMono, ih]
      grind

theorem evMono_monoMul (env : Nat → W) (a b : Mono) :
    evMono env (monoMul a b) = evMono env a * evMono env b := by
  induction a with
  | nil => simp [monoMul, evMono]
  | cons t ts ih =>
    have h : monoMul (t :: ts) b = insAtom t (monoMul ts b) := rfl
    rw [h, evMono_insAtom, ih]
    simp only [evMono]
    grind

theorem ofNat_mod (n : Nat) : BitVec.ofNat 256 (n % 2 ^ 256) = BitVec.ofNat 256 n := by
  apply BitVec.eq_of_toNat_eq
  simp

theorem ofNat_eq_zero_of_mod {n : Nat} (h : n % 2 ^ 256 = 0) : BitVec.ofNat 256 n = 0#256 := by
  rw [← ofNat_mod, h]

theorem evPoly_addMono (env : Nat → W) (c : Nat) (m : Mono) (p : Poly) :
    evPoly env (addMono c m p) = BitVec.ofNat 256 c * evMono env m + evPoly env p := by
  induction p with
  | nil =>
    simp only [addMono]
    split
    · next h => simp [evPoly, ofNat_eq_zero_of_mod h]
    · simp only [evPoly, ofNat_mod]
  | cons x p ih =>
    obtain ⟨d, n⟩ := x
    simp only [addMono]
    split
    · next hmn =>
      subst hmn
      have hs : BitVec.ofNat 256 (c + d) = BitVec.ofNat 256 c + BitVec.ofNat 256 d :=
        BitVec.ofNat_add ..
      split
      · next h =>
        have h0 := ofNat_eq_zero_of_mod h
        rw [hs] at h0
        simp only [evPoly]
        grind
      · simp only [evPoly, ofNat_mod, hs]
        grind
    · split
      · rfl
      · simp only [evPoly, ih]
        grind

theorem evPoly_polyAdd (env : Nat → W) (p q : Poly) :
    evPoly env (polyAdd p q) = evPoly env p + evPoly env q := by
  induction p with
  | nil => simp [polyAdd, evPoly]
  | cons x p ih =>
    have h : polyAdd (x :: p) q = addMono x.1 x.2 (polyAdd p q) := rfl
    rw [h, evPoly_addMono, ih]
    simp only [evPoly]
    grind

theorem evPoly_polyScale (env : Nat → W) (c : Nat) (m : Mono) (p : Poly) :
    evPoly env (polyScale c m p) = BitVec.ofNat 256 c * evMono env m * evPoly env p := by
  induction p with
  | nil => simp [polyScale, evPoly]
  | cons x p ih =>
    have h : polyScale c m (x :: p) =
        addMono (c * x.1 % 2 ^ 256) (monoMul m x.2) (polyScale c m p) := rfl
    have hm : BitVec.ofNat 256 (c * x.1) = BitVec.ofNat 256 c * BitVec.ofNat 256 x.1 :=
      BitVec.ofNat_mul ..
    rw [h, evPoly_addMono, ih, evMono_monoMul, ofNat_mod, hm]
    simp only [evPoly]
    grind

theorem evPoly_polyMul (env : Nat → W) (p q : Poly) :
    evPoly env (polyMul p q) = evPoly env p * evPoly env q := by
  induction p with
  | nil => simp [polyMul, evPoly]
  | cons x p ih =>
    have h : polyMul (x :: p) q = polyAdd (polyScale x.1 x.2 q) (polyMul p q) := rfl
    rw [h, evPoly_polyAdd, evPoly_polyScale, ih]
    simp only [evPoly]
    grind

/-- Read a (normalised) term as a polynomial over its non-ring subterms. -/
def toPoly : Term → Poly
  | .lit n => if n % 2 ^ 256 = 0 then [] else [(n % 2 ^ 256, [])]
  | .bin 0x01 a b => polyAdd (toPoly a) (toPoly b)
  | .bin 0x02 a b => polyMul (toPoly a) (toPoly b)
  | t => [(1, [t])]

theorem evPoly_toPoly (env : Nat → W) (t : Term) : evPoly env (toPoly t) = t.eval env := by
  fun_induction toPoly t with
  | case1 n h => simp [evPoly, Term.eval, ofNat_eq_zero_of_mod h]
  | case2 n h =>
    simp only [evPoly, evMono, Term.eval, ofNat_mod]
    grind
  | case3 a b iha ihb => rw [evPoly_polyAdd, iha, ihb, Term.eval, evBin_add]
  | case4 a b iha ihb => rw [evPoly_polyMul, iha, ihb, Term.eval, evBin_mul]
  | case5 t => simp [evPoly, evMono]

def ofMono : Mono → Term
  | [] => .lit 1
  | [t] => t
  | t :: ts => .bin 0x02 t (ofMono ts)

def ofEntry (c : Nat) (m : Mono) : Term :=
  if m = [] then .lit c else if c = 1 then ofMono m else .bin 0x02 (.lit c) (ofMono m)

def ofPoly : Poly → Term
  | [] => .lit 0
  | [(c, m)] => ofEntry c m
  | (c, m) :: p => .bin 0x01 (ofEntry c m) (ofPoly p)

theorem eval_ofMono (env : Nat → W) (m : Mono) : (ofMono m).eval env = evMono env m := by
  fun_induction ofMono m with
  | case1 => rfl
  | case2 t => simp [evMono]
  | case3 t ts _ ih => simp only [Term.eval, evBin_mul, ih, evMono]

theorem eval_ofEntry (env : Nat → W) (c : Nat) (m : Mono) :
    (ofEntry c m).eval env = BitVec.ofNat 256 c * evMono env m := by
  unfold ofEntry
  split
  · next h => simp [h, Term.eval, evMono]
  · split
    · next h => simp [h, eval_ofMono]
    · simp only [Term.eval, evBin_mul, eval_ofMono]

theorem eval_ofPoly (env : Nat → W) (p : Poly) : (ofPoly p).eval env = evPoly env p := by
  fun_induction ofPoly p with
  | case1 => rfl
  | case2 c m => simp [eval_ofEntry, evPoly]
  | case3 c m p _ ih => simp only [Term.eval, evBin_add, eval_ofEntry, ih, evPoly]

/-- Largest product of term counts that multiplication expands. -/
def expandLimit : Nat := 64

def mkAdd (a b : Term) : Term := ofPoly (polyAdd (toPoly a) (toPoly b))

def mkMul (a b : Term) : Term :=
  let p := toPoly a
  let q := toPoly b
  if p.length * q.length ≤ expandLimit then ofPoly (polyMul p q)
  else if b.lt a then .opq (.bin 0x02 b a) else .opq (.bin 0x02 a b)

def mkNeg (a : Term) : Term := ofPoly (polyScale (2 ^ 256 - 1) [] (toPoly a))
def mkSub (a b : Term) : Term := mkAdd a (mkNeg b)
def mkNot (a : Term) : Term := mkAdd (mkNeg a) (.lit (2 ^ 256 - 1))

theorem eval_mkAdd (env : Nat → W) (a b : Term) :
    (mkAdd a b).eval env = a.eval env + b.eval env := by
  simp only [mkAdd, eval_ofPoly, evPoly_polyAdd, evPoly_toPoly]

theorem eval_mkMul (env : Nat → W) (a b : Term) :
    (mkMul a b).eval env = a.eval env * b.eval env := by
  simp only [mkMul]
  split
  · simp only [eval_ofPoly, evPoly_polyMul, evPoly_toPoly]
  · split
    · simp only [Term.eval, evBin_mul]
      grind
    · simp only [Term.eval, evBin_mul]

theorem allOnes_lit : BitVec.ofNat 256 (2 ^ 256 - 1) = -1#256 := by decide

theorem eval_mkNeg (env : Nat → W) (a : Term) : (mkNeg a).eval env = -a.eval env := by
  simp only [mkNeg, eval_ofPoly, evPoly_polyScale, evPoly_toPoly, evMono, allOnes_lit]
  grind

theorem eval_mkSub (env : Nat → W) (a b : Term) :
    (mkSub a b).eval env = a.eval env - b.eval env := by
  simp only [mkSub, eval_mkAdd, eval_mkNeg]
  grind

theorem eval_mkNot (env : Nat → W) (a : Term) : (mkNot a).eval env = ~~~a.eval env := by
  simp only [mkNot, eval_mkAdd, eval_mkNeg, Term.eval, allOnes_lit, BitVec.not_eq_neg_add]
  grind

/-! ### Bitwise operators: flattened, ordered, constants merged -/

inductive Bit where
  | and | or | xor
  deriving DecidableEq

def Bit.op : Bit → Nat
  | .and => 0x16
  | .or => 0x17
  | .xor => 0x18

def Bit.fn : Bit → Nat → Nat → Nat
  | .and => (· &&& ·)
  | .or => (· ||| ·)
  | .xor => (· ^^^ ·)

def Bit.unit : Bit → Nat
  | .and => 2 ^ 256 - 1
  | .or => 0
  | .xor => 0

def Bit.ev (o : Bit) (x y : W) : W := evBin o.op x y

theorem Bit.ev_comm (o : Bit) (x y : W) : o.ev x y = o.ev y x := by
  cases o <;> simp only [ev, op, evBin_and, evBin_or, evBin_xor]
  · exact BitVec.and_comm ..
  · exact BitVec.or_comm ..
  · exact BitVec.xor_comm ..

theorem Bit.ev_assoc (o : Bit) (x y z : W) : o.ev (o.ev x y) z = o.ev x (o.ev y z) := by
  cases o <;> simp only [ev, op, evBin_and, evBin_or, evBin_xor]
  · exact BitVec.and_assoc ..
  · exact BitVec.or_assoc ..
  · exact BitVec.xor_assoc ..

theorem Bit.ev_left_comm (o : Bit) (x y z : W) : o.ev x (o.ev y z) = o.ev y (o.ev x z) := by
  rw [← ev_assoc, o.ev_comm x y, ev_assoc]

theorem Bit.ev_unit (o : Bit) (x : W) : o.ev (BitVec.ofNat 256 o.unit) x = x := by
  cases o <;> simp only [ev, op, unit, evBin_and, evBin_or, evBin_xor]
  · have h : BitVec.ofNat 256 (2 ^ 256 - 1) = BitVec.allOnes 256 := by decide
    rw [h, BitVec.allOnes_and]
  · exact BitVec.zero_or
  · exact BitVec.zero_xor

theorem Bit.ev_lit (o : Bit) (m n : Nat) :
    BitVec.ofNat 256 (o.fn (m % 2 ^ 256) (n % 2 ^ 256)) =
      o.ev (BitVec.ofNat 256 m) (BitVec.ofNat 256 n) := by
  cases o <;> simp [ev, op, fn, evBin, Word256.binary?, Word256.and, Word256.or, Word256.xor]

/-- A constant and the ordered non-constant operands. -/
abbrev Flat := Nat × List Term

def evFlat (env : Nat → W) (o : Bit) (f : Flat) : W :=
  f.2.foldr (fun t acc => o.ev (t.eval env) acc) (BitVec.ofNat 256 f.1)

def insBit (o : Bit) (t : Term) : List Term → List Term
  | [] => [t]
  | u :: us =>
    if t = u then (if o = .xor then us else u :: us)
    else if t.lt u then t :: u :: us
    else u :: insBit o t us

theorem evFlat_insBit (env : Nat → W) (o : Bit) (t : Term) (k : Nat) (ts : List Term) :
    evFlat env o (k, insBit o t ts) = o.ev (t.eval env) (evFlat env o (k, ts)) := by
  induction ts with
  | nil => rfl
  | cons u us ih =>
    have hc : evFlat env o (k, u :: us) = o.ev (u.eval env) (evFlat env o (k, us)) := rfl
    simp only [insBit]
    split
    · next h =>
      subst h
      split
      · next h =>
        subst h
        rw [hc]
        simp only [Bit.ev, Bit.op, evBin_xor]
        rw [← BitVec.xor_assoc, BitVec.xor_self, BitVec.zero_xor]
      · next h =>
        rw [hc, ← Bit.ev_assoc]
        cases o with
        | and => simp only [Bit.ev, Bit.op, evBin_and, BitVec.and_self]
        | or => simp only [Bit.ev, Bit.op, evBin_or, BitVec.or_self]
        | xor => exact absurd rfl h
    · split
      · rfl
      · have hi : evFlat env o (k, u :: insBit o t us) =
            o.ev (u.eval env) (evFlat env o (k, insBit o t us)) := rfl
        rw [hi, ih, hc, Bit.ev_left_comm]

/-- Merge the operands of `t` into `f`. -/
def flatten (o : Bit) (t : Term) (f : Flat) : Flat :=
  match t with
  | .lit n => (o.fn (n % 2 ^ 256) (f.1 % 2 ^ 256), f.2)
  | .bin p a b => if p = o.op then flatten o a (flatten o b f) else (f.1, insBit o t f.2)
  | _ => (f.1, insBit o t f.2)

theorem evFlat_lit (env : Nat → W) (o : Bit) (n k : Nat) (ts : List Term) :
    evFlat env o (o.fn (n % 2 ^ 256) (k % 2 ^ 256), ts) =
      o.ev (BitVec.ofNat 256 n) (evFlat env o (k, ts)) := by
  induction ts with
  | nil => exact Bit.ev_lit o n k
  | cons u us ih =>
    simp only [evFlat, List.foldr_cons] at ih ⊢
    rw [ih, Bit.ev_left_comm]

theorem evFlat_flatten (env : Nat → W) (o : Bit) (t : Term) (f : Flat) :
    evFlat env o (flatten o t f) = o.ev (t.eval env) (evFlat env o f) := by
  fun_induction flatten o t f with
  | case1 f n => exact evFlat_lit env o n f.1 f.2
  | case2 f a b iha ihb => rw [ihb, iha, ← Bit.ev_assoc, Term.eval]; rfl
  | case3 => exact evFlat_insBit ..
  | case4 => exact evFlat_insBit ..

def rebuild (o : Bit) (k : Nat) : List Term → Term
  | [] => .lit k
  | [t] => if k = o.unit then t else .bin o.op t (.lit k)
  | t :: ts => .bin o.op t (rebuild o k ts)

theorem eval_rebuild (env : Nat → W) (o : Bit) (k : Nat) (ts : List Term) :
    (rebuild o k ts).eval env = evFlat env o (k, ts) := by
  fun_induction rebuild o k ts with
  | case1 => rfl
  | case2 t h =>
    simp only [evFlat, List.foldr_cons, List.foldr_nil]
    rw [h, Bit.ev_comm, Bit.ev_unit]
  | case3 t _ => rfl
  | case4 t ts _ ih =>
    simp only [Term.eval, ih]
    rfl

/-- `some k` when `n = 2 ^ k`. -/
def log2? (n : Nat) : Option Nat := if n = 2 ^ Nat.log2 n then some (Nat.log2 n) else none

theorem log2?_some {n k : Nat} (h : log2? n = some k) : n = 2 ^ k := by
  unfold log2? at h
  split at h
  · next h' => rw [Option.some.injEq] at h; rw [← h]; exact h'
  · cases h

/-- Drop an AND mask that the known width of `t` makes redundant. -/
def maskTerm (t : Term) (k : Nat) : Term :=
  match log2? (k + 1) with
  | some w => if width t ≤ w then t else .bin 0x16 t (.lit k)
  | none => .bin 0x16 t (.lit k)

theorem and_mask {x : W} {w k : Nat} (hk : k + 1 = 2 ^ w) (hx : x.toNat < 2 ^ w) :
    x &&& BitVec.ofNat 256 k = x := by
  apply BitVec.eq_of_toNat_eq
  have hk' : k = 2 ^ w - 1 := by omega
  by_cases h : k < 2 ^ 256
  · rw [BitVec.toNat_and, BitVec.toNat_ofNat, Nat.mod_eq_of_lt h, hk', Nat.and_two_pow_sub_one_eq_mod]
    exact Nat.mod_eq_of_lt hx
  · have hw : 256 ≤ w := by
      apply Decidable.byContradiction
      intro hw
      have : 2 ^ w ≤ 2 ^ 256 := Nat.pow_le_pow_right (by decide) (by omega)
      omega
    have hz : BitVec.ofNat 256 k = BitVec.allOnes 256 := by
      apply BitVec.eq_of_toNat_eq
      obtain ⟨d, rfl⟩ : ∃ d, w = 256 + d := ⟨w - 256, by omega⟩
      have hd : 0 < 2 ^ d := Nat.two_pow_pos d
      obtain ⟨e, he⟩ : ∃ e, 2 ^ d = e + 1 := ⟨2 ^ d - 1, by omega⟩
      rw [Nat.pow_add, he] at hk'
      rw [BitVec.toNat_ofNat, BitVec.toNat_allOnes, hk']
      omega
    rw [hz, BitVec.and_allOnes]

theorem eval_maskTerm (env : Nat → W) (t : Term) (k : Nat) :
    (maskTerm t k).eval env = t.eval env &&& BitVec.ofNat 256 k := by
  unfold maskTerm
  split
  · next w hw =>
    split
    · next hle =>
      refine (and_mask (log2?_some hw) ?_).symm
      exact Nat.lt_of_lt_of_le (width_sound env t) (Nat.pow_le_pow_right (by decide) hle)
    · simp only [Term.eval, evBin_and]
  · simp only [Term.eval, evBin_and]

def mkBit (o : Bit) (a b : Term) : Term :=
  match o, flatten o a (flatten o b (o.unit, [])) with
  | .and, (0, _) => .lit 0
  | .and, (k, [t]) => maskTerm t k
  | .xor, (k, [t]) => if k = 2 ^ 256 - 1 then mkNot t else rebuild .xor k [t]
  | o, (k, ts) => rebuild o k ts

theorem evFlat_and_zero (env : Nat → W) (ts : List Term) : evFlat env .and (0, ts) = 0#256 := by
  induction ts with
  | nil => rfl
  | cons t ts ih =>
    have h : evFlat env .and (0, t :: ts) = Bit.and.ev (t.eval env) (evFlat env .and (0, ts)) := rfl
    rw [h, ih]
    simp only [Bit.ev, Bit.op, evBin_and, BitVec.and_zero]

theorem eval_mkBit (env : Nat → W) (o : Bit) (a b : Term) :
    (mkBit o a b).eval env = o.ev (a.eval env) (b.eval env) := by
  have h : evFlat env o (flatten o a (flatten o b (o.unit, []))) =
      o.ev (a.eval env) (b.eval env) := by
    rw [evFlat_flatten, evFlat_flatten]
    have : evFlat env o (o.unit, []) = BitVec.ofNat 256 o.unit := rfl
    rw [this, o.ev_comm (b.eval env), Bit.ev_unit]
  rw [← h]
  unfold mkBit
  split
  · next heq => rw [heq, evFlat_and_zero]; rfl
  · next heq =>
    rw [heq, eval_maskTerm]
    simp only [evFlat, List.foldr_cons, List.foldr_nil, Bit.ev, Bit.op, evBin_and]
  · next k t heq =>
    rw [heq]
    split
    · next hk =>
      rw [eval_mkNot, hk]
      have h1 : BitVec.ofNat 256 (2 ^ 256 - 1) = BitVec.allOnes 256 := by decide
      simp only [evFlat, List.foldr_cons, List.foldr_nil, Bit.ev, Bit.op, evBin_xor, h1,
        BitVec.xor_allOnes]
    · exact eval_rebuild ..
  · next heq => rw [heq]; exact eval_rebuild ..

/-! ### Comparisons, shifts and division by constants -/

/-- Canonical `iszero`. A polynomial and its negation vanish together, so one of the
    two is kept: a known 0/1 value if there is one, else the smaller term; a doubly negated 0/1 value is itself. -/
def mkIszero (a : Term) : Term :=
  match a with
  | .lit n => .lit (if n % 2 ^ 256 = 0 then 1 else 0)
  | .un 0x15 b => if width b ≤ 1 then b else .un 0x15 a
  | .bin 0x18 x y => pick (mkSub x y)
  | _ => pick a
where
  pick (a : Term) : Term :=
    match a with
    | .lit k => .lit (if k % 2 ^ 256 = 0 then 1 else 0)
    | _ =>
      if width a > 1 ∧ (width (mkNeg a) ≤ 1 ∨ (mkNeg a).lt a) then .un 0x15 (mkNeg a)
      else .un 0x15 a

theorem sub_eq_zero (x y : W) : x - y = 0#256 ↔ x = y := by
  constructor <;> intro h <;> grind

theorem isz_congr {x y : W} (h : x = 0#256 ↔ y = 0#256) : evUn 0x15 x = evUn 0x15 y := by
  simp only [evUn_iszero, h]

theorem eval_litIszero (env : Nat → W) (n : Nat) :
    (Term.lit (if n % 2 ^ 256 = 0 then 1 else 0)).eval env = evUn 0x15 (BitVec.ofNat 256 n) := by
  rw [evUn_iszero]
  have h : BitVec.ofNat 256 n = 0#256 ↔ n % 2 ^ 256 = 0 := by simp [BitVec.toNat_eq]
  simp only [h, Term.eval]
  split <;> rfl

theorem eval_pick (env : Nat → W) (a : Term) :
    (mkIszero.pick a).eval env = evUn 0x15 (a.eval env) := by
  unfold mkIszero.pick
  split
  · exact eval_litIszero ..
  · split
    · simp only [Term.eval, eval_mkNeg]
      exact isz_congr BitVec.neg_eq_zero_iff
    · rfl

theorem eval_mkIszero (env : Nat → W) (a : Term) :
    (mkIszero a).eval env = evUn 0x15 (a.eval env) := by
  unfold mkIszero
  split
  · exact eval_litIszero ..
  · next b =>
    split
    · next h =>
      have hb : (b.eval env).toNat < 2 ^ 1 :=
        Nat.lt_of_lt_of_le (width_sound env b) (Nat.pow_le_pow_right (by decide) h)
      simp only [Term.eval, evUn_iszero]
      by_cases h0 : b.eval env = 0#256
      · simp [h0]
      · have h1 : b.eval env = 1#256 := by
          apply BitVec.eq_of_toNat_eq
          have : (b.eval env).toNat ≠ 0 := fun h => h0 (BitVec.eq_of_toNat_eq h)
          simp only [BitVec.toNat_ofNat]
          omega
        simp [h1]
    · rfl
  · next x y =>
    rw [eval_pick, eval_mkSub, Term.eval, evBin_xor]
    apply isz_congr
    rw [sub_eq_zero, BitVec.xor_eq_zero_iff]
  · exact eval_pick ..

def mkEq (a b : Term) : Term := mkIszero (mkSub a b)

theorem eval_mkEq (env : Nat → W) (a b : Term) :
    (mkEq a b).eval env = evBin 0x14 (a.eval env) (b.eval env) := by
  rw [mkEq, eval_mkIszero, eval_mkSub, evUn_iszero, evBin_eq]
  simp only [sub_eq_zero]

def mkLt (a b : Term) : Term :=
  if a = b then .lit 0
  else if b = .lit 0 then .lit 0
  else if b = .lit 1 then mkIszero a
  else if a = .lit 0 then mkIszero (mkIszero b)
  else .bin 0x10 a b

theorem eval_mkLt (env : Nat → W) (a b : Term) :
    (mkLt a b).eval env = evBin 0x10 (a.eval env) (b.eval env) := by
  unfold mkLt
  split
  · next h => rw [h, evBin_lt]; simp [Term.eval]
  · split
    · next h => rw [h, evBin_lt]; simp [Term.eval]
    · split
      · next h =>
        rw [h, eval_mkIszero, evBin_lt, evUn_iszero]
        simp [Term.eval, BitVec.toNat_eq]
      · split
        · next h =>
          rw [h, eval_mkIszero, eval_mkIszero, evBin_lt]
          simp only [evUn_iszero, Term.eval, BitVec.toNat_eq, BitVec.toNat_ofNat]
          by_cases h0 : (b.eval env).toNat = 0
          · simp [h0]
          · simp [h0, Nat.pos_of_ne_zero h0]
        · rfl

def mkShr (k : Nat) (a : Term) : Term :=
  if k ≥ 256 then .lit 0
  else if k = 0 then a
  else if width a ≤ k then .lit 0
  else match a with
    | .bin 0x1c (.lit j) b =>
      if j < 256 then (if j + k ≥ 256 then .lit 0 else .bin 0x1c (.lit (j + k)) b)
      else .bin 0x1c (.lit k) a
    | _ => .bin 0x1c (.lit k) a

theorem evBin_shr_lit {k : Nat} (h : k < 256) (x : W) :
    evBin 0x1c (BitVec.ofNat 256 k) x = BitVec.ofNat 256 (x.toNat / 2 ^ k) := by
  have : k % 2 ^ 256 = k := Nat.mod_eq_of_lt (by omega)
  rw [evBin_shr, BitVec.toNat_ofNat, this, ite_eq_right (by omega)]

theorem eval_mkShr (env : Nat → W) {k : Nat} (hk : k < 2 ^ 256) (a : Term) :
    (mkShr k a).eval env = evBin 0x1c (BitVec.ofNat 256 k) (a.eval env) := by
  unfold mkShr
  split
  · next h =>
    rw [evBin_shr, BitVec.toNat_ofNat, Nat.mod_eq_of_lt hk, ite_eq_left h]
    rfl
  · next hlt =>
    have hlt' : k < 256 := by omega
    split
    · next h => rw [evBin_shr_lit hlt', h]; simp
    · split
      · next h =>
        have hw : (a.eval env).toNat < 2 ^ k :=
          Nat.lt_of_lt_of_le (width_sound env a) (Nat.pow_le_pow_right (by decide) h)
        rw [evBin_shr_lit hlt', Nat.div_eq_of_lt hw]
        rfl
      · split
        · next j b _ =>
          split
          · next hj =>
            have hb := (b.eval env).isLt
            have hm : (b.eval env).toNat / 2 ^ j < 2 ^ 256 :=
              Nat.lt_of_le_of_lt (Nat.div_le_self _ _) hb
            have hr : evBin 0x1c (BitVec.ofNat 256 k) ((Term.bin 0x1c (.lit j) b).eval env) =
                BitVec.ofNat 256 ((b.eval env).toNat / 2 ^ (j + k)) := by
              rw [Term.eval, Term.eval, evBin_shr_lit hj, evBin_shr_lit hlt', BitVec.toNat_ofNat,
                Nat.mod_eq_of_lt hm, Nat.div_div_eq_div_mul, ← Nat.pow_add]
            split
            · next hjk =>
              have hz : (b.eval env).toNat < 2 ^ (j + k) :=
                Nat.lt_of_lt_of_le hb (Nat.pow_le_pow_right (by decide) hjk)
              rw [hr, Nat.div_eq_of_lt hz]
              rfl
            · next hjk =>
              rw [hr, Term.eval, Term.eval, evBin_shr_lit (by omega)]
          · rfl
        · rfl

def mkUn (op : Nat) (a : Term) : Term :=
  if op = 0x15 then mkIszero a
  else if op = 0x19 then mkNot a
  else match a with
    | .lit n => .lit (evUn op (BitVec.ofNat 256 n)).toNat
    | _ => .un op a

theorem eval_mkUn (env : Nat → W) (op : Nat) (a : Term) :
    (mkUn op a).eval env = evUn op (a.eval env) := by
  unfold mkUn
  split
  · next h => rw [h, eval_mkIszero]
  · split
    · next h => rw [h, eval_mkNot, evUn_not]
    · split
      · simp [Term.eval]
      · rfl

/-- Two-operand rules that need a constant left operand (shifts) or right operand
    (division and remainder by a power of two). -/
def mkConst (op : Nat) (a b : Term) : Option Term :=
  match op, a, b with
  | 0x1b, .lit k, x =>
    if k < 2 ^ 256 then some (if k ≥ 256 then .lit 0 else mkMul (.lit (2 ^ k)) x) else none
  | 0x1c, .lit k, x => if k < 2 ^ 256 then some (mkShr k x) else none
  | 0x04, x, .lit n =>
    match log2? n with
    | some k => if k < 256 then some (mkShr k x) else none
    | none => none
  | 0x06, x, .lit n =>
    match log2? n with
    | some k => if k < 256 then some (mkBit .and x (.lit (2 ^ k - 1))) else none
    | none => none
  | _, _, _ => none

theorem two_pow_lt {k : Nat} (h : k < 256) : 2 ^ k < 2 ^ 256 :=
  Nat.pow_lt_pow_right (by decide) h

theorem eval_mkConst (env : Nat → W) {op : Nat} {a b t : Term} (h : mkConst op a b = some t) :
    t.eval env = evBin op (a.eval env) (b.eval env) := by
  unfold mkConst at h
  split at h
  · next k x =>
    split at h
    · next hk =>
      cases h
      rw [Term.eval, evBin_shl, BitVec.toNat_ofNat, Nat.mod_eq_of_lt hk]
      split
      · rfl
      · rw [eval_mkMul]
        exact BitVec.mul_comm ..
    · cases h
  · next k x =>
    split at h
    · next hk => cases h; exact eval_mkShr env hk _
    · cases h
  · next x n =>
    split at h
    · next k hk =>
      split at h
      · next hlt =>
        cases h
        rw [eval_mkShr env (by omega), evBin_shr_lit hlt, evBin_div, log2?_some hk, Term.eval,
          BitVec.toNat_ofNat, Nat.mod_eq_of_lt (two_pow_lt hlt)]
      · cases h
    · cases h
  · next x n =>
    split at h
    · next k hk =>
      split at h
      · next hlt =>
        cases h
        have hp : 0 < 2 ^ k := Nat.two_pow_pos k
        have h1 := two_pow_lt hlt
        rw [eval_mkBit, evBin_mod, log2?_some hk, Term.eval, Term.eval, BitVec.toNat_ofNat,
          Nat.mod_eq_of_lt h1, ite_eq_right (by omega)]
        apply BitVec.eq_of_toNat_eq
        rw [Bit.ev, Bit.op, evBin_and, BitVec.toNat_and, BitVec.toNat_ofNat, BitVec.toNat_ofNat,
          Nat.mod_eq_of_lt (by omega : 2 ^ k - 1 < 2 ^ 256), Nat.and_two_pow_sub_one_eq_mod]
        exact (Nat.mod_eq_of_lt (Nat.lt_trans (Nat.mod_lt _ hp) h1)).symm
      · cases h
    · cases h
  · cases h

def mkBin (op : Nat) (a b : Term) : Term :=
  if op = 0x01 then mkAdd a b
  else if op = 0x02 then mkMul a b
  else if op = 0x03 then mkSub a b
  else if op = 0x16 then mkBit .and a b
  else if op = 0x17 then mkBit .or a b
  else if op = 0x18 then mkBit .xor a b
  else if op = 0x14 then mkEq a b
  else if op = 0x10 then mkLt a b
  else if op = 0x11 then mkLt b a
  else match a, b with
    | .lit m, .lit n => .lit (evBin op (BitVec.ofNat 256 m) (BitVec.ofNat 256 n)).toNat
    | _, _ =>
      if op = 0x13 then mkSlt b a
      else if op = 0x12 then mkSlt a b
      else (mkConst op a b).getD (.bin op a b)
where
  mkSlt (a b : Term) : Term := if a = b then .lit 0 else .bin 0x12 a b

theorem eval_mkSlt (env : Nat → W) (a b : Term) :
    (mkBin.mkSlt a b).eval env = evBin 0x12 (a.eval env) (b.eval env) := by
  unfold mkBin.mkSlt
  split
  · next h => rw [h, evBin_slt_self]; rfl
  · rfl

theorem eval_mkBin (env : Nat → W) (op : Nat) (a b : Term) :
    (mkBin op a b).eval env = evBin op (a.eval env) (b.eval env) := by
  unfold mkBin
  split
  · next h => rw [h, eval_mkAdd, evBin_add]
  split
  · next h => rw [h, eval_mkMul, evBin_mul]
  split
  · next h => rw [h, eval_mkSub, evBin_sub]
  split
  · next h => rw [h, eval_mkBit]; rfl
  split
  · next h => rw [h, eval_mkBit]; rfl
  split
  · next h => rw [h, eval_mkBit]; rfl
  split
  · next h => rw [h, eval_mkEq]
  split
  · next h => rw [h, eval_mkLt]
  split
  · next h => rw [h, eval_mkLt, evBin_gt]
  split
  · simp [Term.eval]
  split
  · next h => rw [h, eval_mkSlt, evBin_sgt]
  split
  · next h => rw [h, eval_mkSlt]
  cases hc : mkConst op a b with
  | none => rfl
  | some t => exact eval_mkConst env hc

/-- ADDMOD and MULMOD commute in their first two operands. -/
def mkTern (op : Nat) (a b c : Term) : Term :=
  match a, b, c with
  | .lit l, .lit m, .lit n =>
    .lit (evTern op (BitVec.ofNat 256 l) (BitVec.ofNat 256 m) (BitVec.ofNat 256 n)).toNat
  | _, _, _ => if b.lt a then .tern op b a c else .tern op a b c

theorem evTern_comm (op : Nat) (x y z : W) : evTern op x y z = evTern op y x z := by
  unfold evTern Word256.ternary?
  split
  · next g h =>
    split at h
    · cases h; simp only [Word256.addmod, Nat.add_comm]
    · cases h; simp only [Word256.mulmod, Nat.mul_comm]
    · cases h
  · rfl

theorem eval_mkTern (env : Nat → W) (op : Nat) (a b c : Term) :
    (mkTern op a b c).eval env = evTern op (a.eval env) (b.eval env) (c.eval env) := by
  unfold mkTern
  split
  · simp [Term.eval]
  · split
    · exact evTern_comm ..
    · rfl

end RewriteCert
