import GpuEvm.Sum

/-!
# States, transactions, block order and lanes

A state maps every location to a cell. An absent key reads as the zero cell, so a missing table
record and a record that holds zeros are the same state.

A transaction is modelled by what it does from every state it could start in: the state it
leaves, its receipt, and what the kernel records about it. The names on the right are the bits
of `shaders/abi.h`, the numbers are the rules of `DESIGN.md`.

* `obs`: locations it observed exactly: `GE_ACC_BAL`, `GE_ACC_CODE`, every slot it touched,
* `own`: accounts whose nonce it read or changed: `GE_ACC_SPEND` (rule 11),
* `low`: accounts whose balance it compared with an amount, always with the answer "enough", and the
  least margin that was left: `GE_ACC_SPEND` or `GE_ACC_PAY` (rules 11 and 13),
* `floor`: the same question leaves no mark when the group itself has added enough money before. This
  is the balance that such questions need at the start of the transaction,
* `asked`: accounts of which it learned that they are not empty (rule 12),
* `wr`: locations with another value at the end of the transaction than at its start, and the code
  of every account that it deleted: `GE_ACC_WRITE`, `GE_ACC_CODE_WRITE` (rules 2 and 12),
* `mv`: the change of a balance that it neither observed nor owns: `GE_ACC_ADD`, `GE_ACC_PAY`.

`Tx.Frame` collects what the kernel must guarantee about these records. The proofs use nothing
else about the EVM, and `Program.lean` derives `Tx.Frame` for every program that touches the
state only through the interface of `state.h`.
-/

namespace GpuEvm

variable {Rcpt : Type}

/-- A location of the state. Addresses and keys are numbers. -/
inductive Loc where
  /-- Nonce and balance of an account. -/
  | acct (a : Nat)
  /-- Code of an account. -/
  | code (a : Nat)
  /-- Storage slot. -/
  | slot (a key : Nat)
deriving DecidableEq

/-- What a location holds. The word is the nonce, the identity of the code (0 for no code) or the
value of the slot. Only accounts have a balance. Balances here are mathematical integers.
The word-level checks in `Carry.lean` require separate bounds on credits. -/
@[ext]
structure Cell where
  /-- Nonce, code or slot value. -/
  word : Nat
  /-- Balance. -/
  bal : Int
deriving DecidableEq

/-- The cell after its balance changed by `n`. -/
def Cell.move (c : Cell) (n : Int) : Cell := ⟨c.word, c.bal + n⟩

theorem Cell.move_zero (c : Cell) : c.move 0 = c := by simp [Cell.move]

theorem Cell.move_move (c : Cell) (a b : Int) : (c.move a).move b = c.move (a + b) := by
  simp [Cell.move, Int.add_assoc]

theorem Cell.move_comm (c : Cell) (a b : Int) : (c.move a).move b = (c.move b).move a := by
  rw [Cell.move_move, Cell.move_move, Int.add_comm]

/-- Nonce or balance are not zero. -/
def Cell.Used (c : Cell) : Prop := c.word ≠ 0 ∨ 0 < c.bal

instance (c : Cell) : Decidable c.Used := inferInstanceAs (Decidable (_ ∨ _))

theorem Cell.Used.move {c : Cell} (h : c.Used) {n : Int} (hn : 0 ≤ n) : (c.move n).Used :=
  h.imp id fun hb => by simp only [Cell.move]; omega

theorem Cell.used_of_pos {c : Cell} (hc : 0 ≤ c.bal) {n : Int} (hn : 0 < n) : (c.move n).Used :=
  Or.inr (by simp only [Cell.move]; omega)

/-- A state maps every location to a cell. -/
abbrev State := Loc → Cell

/-- The account is not empty: it has a nonce, a balance or code. -/
def Alive (s : State) (a : Nat) : Prop := (s (.acct a)).Used ∨ (s (.code a)).word ≠ 0

instance (s : State) (a : Nat) : Decidable (Alive s a) := inferInstanceAs (Decidable (_ ∨ _))

/-- No balance is negative. -/
def Funded (s : State) : Prop := ∀ l, 0 ≤ (s l).bal

/-- A transaction and what the kernel records about it, for every start state. -/
structure Tx (Rcpt : Type) where
  /-- State at the end of the transaction. -/
  post : State → State
  /-- Receipt: status, gas, output, logs. -/
  rcpt : State → Rcpt
  /-- Locations observed exactly. -/
  obs : State → Loc → Prop
  /-- Accounts whose nonce it read or changed. -/
  own : State → Loc → Prop
  /-- Least margin `balance - amount` of its questions, all answered with "enough". `none` without
  a question. -/
  low : State → Loc → Option Int
  /-- Balance that it must find so that money of its own group covers the questions without a mark. -/
  floor : State → Loc → Int
  /-- Accounts of which it learned that they are not empty. -/
  asked : State → Nat → Prop
  /-- Written locations. -/
  wr : State → Loc → Prop
  /-- Credits minus debits where it neither observed nor owns the account. -/
  mv : State → Loc → Int

/-- The transaction observed the location, owns it, or compared its balance. -/
def Tx.Marked (x : Tx Rcpt) (s : State) (l : Loc) : Prop :=
  x.obs s l ∨ x.own s l ∨ ∃ y, x.low s l = some y

/-- As far as the transaction can tell, `t` is the state `s` after others changed the balances by
`f`: not at all where it observed the balance, not downwards where it owns the account, by no
more than the margin where it compared the balance. -/
structure Tx.Near (x : Tx Rcpt) (s : State) (f : Loc → Int) (t : State) : Prop where
  obs : ∀ l, x.obs s l → f l = 0
  own : ∀ l, x.own s l → 0 ≤ f l
  low : ∀ l y, x.low s l = some y → 0 ≤ y + f l
  moved : ∀ l, x.Marked s l → t l = (s l).move (f l)
  floor : ∀ l, x.floor s l ≤ (t l).bal
  alive : ∀ a, x.asked s a → Alive s a → Alive t a
  funded : Funded t

/-- The frame properties. `base` is the base state of the batch: the records say what the group
relies on beyond the money that it added to the base balance itself. -/
structure Tx.Frame (base : State) (x : Tx Rcpt) : Prop where
  /-- The changes of others do not change the receipt. -/
  rcpt_near : ∀ {s f t}, x.Near s f t → x.rcpt t = x.rcpt s
  /-- On a marked location the transaction commutes with the changes of others. -/
  marked : ∀ {s f t}, x.Near s f t → ∀ l, x.Marked s l → x.post t l = (x.post s l).move (f l)
  /-- Where it neither observed nor owns the location it only moves the balance, whatever the
  cell holds. -/
  free : ∀ {s f t}, x.Near s f t → ∀ l, ¬ (x.obs s l ∨ x.own s l) →
    x.post t l = (t l).move (x.mv s l)
  /-- Without the written flag an observed or owned location keeps its value. -/
  unwritten : ∀ {s l}, x.obs s l ∨ x.own s l → ¬ x.wr s l → x.post s l = s l
  mv_fixed : ∀ {s l}, x.obs s l ∨ x.own s l → x.mv s l = 0
  wr_fixed : ∀ {s l}, x.wr s l → x.obs s l ∨ x.own s l
  /-- Every debit asked first. At the end the credits outweigh the debits, or the group has not
  touched the base balance, or the balance is not below the least margin. -/
  spent : ∀ {s l}, ¬ (x.obs s l ∨ x.own s l) → 0 ≤ x.mv s l ∨
    (base l).bal ≤ (s l).bal + x.mv s l ∨ ∃ y, x.low s l = some y ∧ y ≤ (s l).bal + x.mv s l
  /-- Every answer was "enough". -/
  low_nonneg : ∀ {s l y}, x.low s l = some y → 0 ≤ y
  /-- A question without a mark asked for no more than the group had added. -/
  floor_le : ∀ s l, x.floor s l ≤ max 0 ((s l).bal - (base l).bal)
  funded : ∀ {s}, Funded s → Funded (x.post s)
  /-- The question whether an account is empty reads its code. -/
  asked_code : ∀ {s a}, x.asked s a → x.obs s (.code a)
  /-- An account that pays without a change of its nonce runs code. -/
  payer_code : ∀ {s a}, ¬ (x.obs s (.acct a) ∨ x.own s (.acct a)) → x.mv s (.acct a) < 0 →
    x.obs s (.code a) ∧ (s (.code a)).word ≠ 0
  /-- Code changes together with the nonce (creation, set-code) or in a deletion. -/
  code_fixed : ∀ {s a}, x.wr s (.code a) → x.obs s (.acct a) ∨ x.own s (.acct a)
  /-- A transaction that makes an account empty flags its code as written. -/
  dead : ∀ {s a}, Alive s a → ¬ Alive (x.post s) a → x.wr s (.code a)
  /-- Nonce and balance fall to zero only when the code was read. -/
  drained : ∀ {s a}, (s (.acct a)).Used → ¬ (x.post s (.acct a)).Used → x.obs s (.code a)

section Frame
variable {base : State} {x : Tx Rcpt}

/-- Every transaction runs in its lane on a state that it takes for the real one. -/
theorem Tx.Frame.near_refl (h : x.Frame base) (hb : Funded base) {s : State} (hs : Funded s) :
    x.Near s (fun _ => 0) s where
  obs _ _ := rfl
  own _ _ := Int.le_refl 0
  low _ y hy := by have := h.low_nonneg hy; omega
  moved _ _ := (Cell.move_zero _).symm
  floor l := by
    have h1 := h.floor_le s l
    have h2 := hs l
    have h3 := hb l
    omega
  alive _ _ := id
  funded := hs

theorem Tx.Frame.free_self (h : x.Frame base) (hb : Funded base) {s : State} (hs : Funded s)
    {l : Loc} (hl : ¬ (x.obs s l ∨ x.own s l)) : x.post s l = (s l).move (x.mv s l) :=
  h.free (h.near_refl hb hs) l hl

/-- The records contain every location whose value at the end of the transaction differs from
the value at its start. -/
theorem Tx.Frame.recorded_of_changed (h : x.Frame base) (hb : Funded base) {s : State}
    (hs : Funded s) {l : Loc} (hc : x.post s l ≠ s l) : x.wr s l ∨ x.mv s l ≠ 0 := by
  by_cases hf : x.obs s l ∨ x.own s l
  · exact Or.inl (Classical.byContradiction fun hw => hc (h.unwritten hf hw))
  · refine Or.inr fun h0 => hc ?_
    rw [h.free_self hb hs hf, h0, Cell.move_zero]

/-- The frame properties of a transaction that only reads and writes storage. -/
theorem Tx.Frame.of_storage (hown : ∀ s l, ¬ x.own s l) (hlow : ∀ s l, x.low s l = none)
    (hfloor : ∀ s l, x.floor s l = 0) (hask : ∀ s a, ¬ x.asked s a) (hmv : ∀ s l, x.mv s l = 0)
    (hrcpt : ∀ s t, (∀ l, x.obs s l → t l = s l) → x.rcpt t = x.rcpt s)
    (hpost : ∀ s t, (∀ l, x.obs s l → t l = s l) → ∀ l, x.obs s l → x.post t l = x.post s l)
    (hkeep : ∀ s t, (∀ l, x.obs s l → t l = s l) → ∀ l, ¬ x.wr s l → x.post t l = t l)
    (hwr : ∀ s l, x.wr s l → x.obs s l ∧ ∃ a key, l = .slot a key)
    (hbal : ∀ s l, (x.post s l).bal = (s l).bal) : x.Frame base := by
  have agree : ∀ {s f t}, x.Near s f t → ∀ l, x.obs s l → t l = s l := fun hn l ho => by
    rw [hn.moved l (Or.inl ho), hn.obs l ho, Cell.move_zero]
  have same : ∀ s l, ¬ x.wr s l → x.post s l = s l := fun s l h => hkeep s s (fun _ _ => rfl) l h
  have acct : ∀ s a, x.post s (.acct a) = s (.acct a) := fun s a => same s _ fun hw => by
    obtain ⟨_, _, _, h⟩ := hwr s _ hw
    cases h
  have code : ∀ s a, x.post s (.code a) = s (.code a) := fun s a => same s _ fun hw => by
    obtain ⟨_, _, _, h⟩ := hwr s _ hw
    cases h
  constructor
  case rcpt_near => exact fun hn => hrcpt _ _ (agree hn)
  case marked =>
    intro s f t hn l hm
    rcases hm with ho | ho | ⟨y, hy⟩
    · rw [hpost s t (agree hn) l ho, hn.obs l ho, Cell.move_zero]
    · exact absurd ho (hown s l)
    · rw [hlow] at hy
      cases hy
  case free =>
    intro s f t hn l hl
    rw [hmv, Cell.move_zero]
    exact hkeep s t (agree hn) l fun hw => hl (Or.inl (hwr s l hw).1)
  case unwritten => exact fun _ hw => same _ _ hw
  case mv_fixed => exact fun _ => hmv _ _
  case wr_fixed => exact fun hw => Or.inl (hwr _ _ hw).1
  case spent => exact fun _ => Or.inl (Int.le_of_eq (hmv _ _).symm)
  case low_nonneg => exact fun hy => by rw [hlow] at hy; cases hy
  case floor_le => exact fun s l => by rw [hfloor]; exact Int.le_max_left _ _
  case funded => exact fun hs l => by rw [hbal]; exact hs l
  case asked_code => exact fun ha => absurd ha (hask _ _)
  case payer_code => exact fun _ hv => absurd hv (by rw [hmv]; exact Int.lt_irrefl 0)
  case code_fixed =>
    intro s a hw
    obtain ⟨_, _, _, h⟩ := hwr s _ hw
    cases h
  case dead => exact fun ha hd => absurd (by rwa [Alive, acct, code]) hd
  case drained => exact fun ha hd => absurd (by rwa [acct]) hd

end Frame

/-- A batch: the base state and the transactions `tx 0 .. tx (size - 1)` in block order. -/
structure Batch (Rcpt : Type) where
  /-- State before the batch. The execution kernel never writes it. -/
  base : State
  /-- Transactions by position in the block. -/
  tx : Nat → Tx Rcpt
  /-- Number of transactions. -/
  size : Nat

/-- No base balance is negative and every transaction has the frame properties. -/
structure Batch.Frame (b : Batch Rcpt) : Prop where
  base : Funded b.base
  tx : ∀ i, i < b.size → (b.tx i).Frame b.base

/-- The state before transaction `i` when the batch runs one by one in block order. -/
def seqState (b : Batch Rcpt) : Nat → State
  | 0 => b.base
  | i + 1 => (b.tx i).post (seqState b i)

/-- The receipt of transaction `i` in sequential execution. -/
def seqRcpt (b : Batch Rcpt) (i : Nat) : Rcpt :=
  (b.tx i).rcpt (seqState b i)

/-- Block order with credits from outside: after transaction `i` every location `l` receives
`e i l`. The fees that a block builder earns are such credits. -/
def paidState (b : Batch Rcpt) (e : Nat → Loc → Nat) : Nat → State
  | 0 => b.base
  | i + 1 => fun l => ((b.tx i).post (paidState b e i) l).move (e i l)

theorem paidState_zero (b : Batch Rcpt) : ∀ i, paidState b (fun _ _ => 0) i = seqState b i
  | 0 => rfl
  | i + 1 => by
    funext l
    simp only [paidState, seqState]
    rw [paidState_zero b i]
    exact Cell.move_zero _

/-- `g i` is the group of transaction `i`. The lane of group `k` starts from the base state and
runs the members of `k` in block order. This is its state when it has passed position `i`. -/
def laneState (b : Batch Rcpt) (g : Nat → Nat) (k : Nat) : Nat → State
  | 0 => b.base
  | i + 1 => if g i = k then (b.tx i).post (laneState b g k i) else laneState b g k i

/-- The receipt of transaction `i` as its own lane produces it. -/
def laneRcpt (b : Batch Rcpt) (g : Nat → Nat) (i : Nat) : Rcpt :=
  (b.tx i).rcpt (laneState b g (g i) i)

theorem laneState_succ_of_eq {b : Batch Rcpt} {g : Nat → Nat} {k i : Nat} (h : g i = k) :
    laneState b g k (i + 1) = (b.tx i).post (laneState b g k i) := by
  simp [laneState, h]

theorem laneState_succ_of_ne {b : Batch Rcpt} {g : Nat → Nat} {k i : Nat} (h : g i ≠ k) :
    laneState b g k (i + 1) = laneState b g k i := by
  simp [laneState, h]

theorem laneState_funded {b : Batch Rcpt} (hb : b.Frame) {g : Nat → Nat} {k : Nat} :
    ∀ {i : Nat}, i ≤ b.size → Funded (laneState b g k i)
  | 0, _ => hb.base
  | i + 1, hi => by
    have ih := laneState_funded hb (g := g) (k := k) (Nat.le_of_succ_le hi)
    by_cases hg : g i = k
    · rw [laneState_succ_of_eq hg]
      exact (hb.tx i hi).funded ih
    · rwa [laneState_succ_of_ne hg]

theorem paidState_funded {b : Batch Rcpt} (hb : b.Frame) {e : Nat → Loc → Nat} :
    ∀ {i : Nat}, i ≤ b.size → Funded (paidState b e i)
  | 0, _ => hb.base
  | i + 1, hi => fun l => by
    have h := (hb.tx i hi).funded (paidState_funded hb (e := e) (Nat.le_of_succ_le hi)) l
    simp only [paidState, Cell.move]
    omega

/-- A lane depends only on which transactions belong to its group, not on the other groups. -/
theorem laneState_congr {b : Batch Rcpt} {g g' : Nat → Nat} {k : Nat} :
    ∀ {i : Nat}, (∀ j, j < i → (g j = k ↔ g' j = k)) → laneState b g k i = laneState b g' k i
  | 0, _ => rfl
  | i + 1, h => by
    have ih : laneState b g k i = laneState b g' k i :=
      laneState_congr fun j hj => h j (Nat.lt_succ_of_lt hj)
    have hi := h i (Nat.lt_succ_self i)
    by_cases hg : g i = k
    · rw [laneState_succ_of_eq hg, laneState_succ_of_eq (hi.mp hg), ih]
    · rw [laneState_succ_of_ne hg, laneState_succ_of_ne fun h' => hg (hi.mpr h'), ih]

/-- A lane without members keeps the base state. -/
theorem laneState_empty {b : Batch Rcpt} {g : Nat → Nat} {k : Nat} :
    ∀ {i : Nat}, (∀ j, j < i → g j ≠ k) → laneState b g k i = b.base
  | 0, _ => rfl
  | i + 1, h => by
    rw [laneState_succ_of_ne (h i (Nat.lt_succ_self i)),
      laneState_empty fun j hj => h j (Nat.lt_succ_of_lt hj)]

/-- One group that holds the whole batch is sequential execution (`GE_PF_SERIAL`). -/
theorem laneState_single {b : Batch Rcpt} {g : Nat → Nat} {k : Nat} :
    ∀ {i : Nat}, (∀ j, j < i → g j = k) → laneState b g k i = seqState b i
  | 0, _ => rfl
  | i + 1, h => by
    rw [laneState_succ_of_eq (h i (Nat.lt_succ_self i)),
      laneState_single fun j hj => h j (Nat.lt_succ_of_lt hj)]
    rfl

/-- Some transaction of group `k` before position `n` has the record `m`. Nothing removes a
record: the flags are sticky across the transactions of a group. -/
def Recorded (b : Batch Rcpt) (g : Nat → Nat) (k n : Nat) (m : Tx Rcpt → State → Prop) : Prop :=
  ∃ j, j < n ∧ g j = k ∧ m (b.tx j) (laneState b g k j)

theorem Recorded.mono {b : Batch Rcpt} {g : Nat → Nat} {k m n : Nat} {r : Tx Rcpt → State → Prop}
    (hmn : m ≤ n) (h : Recorded b g k m r) : Recorded b g k n r := by
  obtain ⟨j, hj, hg, ho⟩ := h
  exact ⟨j, Nat.lt_of_lt_of_le hj hmn, hg, ho⟩

/-- Group `k` observed `l` exactly before position `n`. -/
def laneObs (b : Batch Rcpt) (g : Nat → Nat) (k n : Nat) (l : Loc) : Prop :=
  Recorded b g k n fun x s => x.obs s l

/-- Group `k` owns the account `l`. -/
def laneOwn (b : Batch Rcpt) (g : Nat → Nat) (k n : Nat) (l : Loc) : Prop :=
  Recorded b g k n fun x s => x.own s l

/-- Group `k` compared the balance of `l`. -/
def lanePay (b : Batch Rcpt) (g : Nat → Nat) (k n : Nat) (l : Loc) : Prop :=
  Recorded b g k n fun x s => ∃ y, x.low s l = some y

/-- Sticky written flag of group `k`. A later transaction never clears it. -/
def laneWr (b : Batch Rcpt) (g : Nat → Nat) (k n : Nat) (l : Loc) : Prop :=
  Recorded b g k n fun x s => x.wr s l

/-- Some transaction of group `k` moved the balance of `l` without observing it. -/
def laneMv (b : Batch Rcpt) (g : Nat → Nat) (k n : Nat) (l : Loc) : Prop :=
  Recorded b g k n fun x s => x.mv s l ≠ 0

/-- What group `k` added to the balance of `l` without observing it, before position `n`. -/
def laneSum (b : Batch Rcpt) (g : Nat → Nat) (k n : Nat) (l : Loc) : Int :=
  total (fun j => if g j = k then (b.tx j).mv (laneState b g k j) l else 0) n

/-- How much of the base balance of `l` group `k` needs (`R` of rule 13): the base balance minus the
least margin of its questions, 0 when no question went below the base balance. -/
def laneNeed (b : Batch Rcpt) (g : Nat → Nat) (k : Nat) : Nat → Loc → Int
  | 0, _ => 0
  | i + 1, l =>
    match if g i = k then (b.tx i).low (laneState b g k i) l else none with
    | none => laneNeed b g k i l
    | some y => max (laneNeed b g k i l) ((b.base l).bal - y)

end GpuEvm
