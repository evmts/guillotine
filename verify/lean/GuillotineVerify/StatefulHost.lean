import Std.Tactic.BVDecide

/-!
# Formal Verification of Stateful Host Operations, UndoLog/Journal Atomicity,
# EIP-2200/3529 SSTORE, EIP-1153 TSTORE, EIP-2929 AccessList & EIP-6780 SELFDESTRUCT

Verifies the core consensus invariants of `src/storage/`:
  1. `undo_log.zig` / `database.zig`: exact bit-for-bit snapshot/revert atomicity for
     arbitrary sequences of account, persistent storage, transient storage, and code writes,
     including nested child-frame reverts.
  2. `self_destruct.zig`: exact checkpoint/revert restoration including repeated
     `SELFDESTRUCT` beneficiary replacements.
  3. `access_list.zig`: EIP-2929 warm/cold checkpoint/revert atomicity and gas bounds.
  4. EIP-2200 / EIP-3529 `SSTORE` gas & refund state machine (2300 stipend guard,
     gas range bounds, 1/5 refund cap, no-op zero-refund).
  5. EIP-6780 `SELFDESTRUCT` balance conservation.
-/

namespace GuillotineVerify.StatefulHost

abbrev Addr := BitVec 160
abbrev Word := BitVec 256
abbrev CodeHash := BitVec 256

-- ============================================================================
-- 1. Database + UndoLog Snapshot/Revert Atomicity (`src/storage/undo_log.zig`)
-- ============================================================================

structure Account where
  balance : Word
  nonce : Nat
  codeHash : CodeHash
  deriving DecidableEq

/-- Unified mutable database state across accounts, persistent storage,
    EIP-1153 transient storage, and deployed bytecode. -/
structure DbState where
  accounts  : Addr → Option Account
  storage   : Addr → Word → Option Word
  transient : Addr → Word → Option Word
  code      : CodeHash → Option (List UInt8)

/-- Single undo record mirroring `undo_log.zig:Record`. -/
inductive UndoRecord where
  | account   (addr : Addr) (prev : Option Account)
  | storage   (addr : Addr) (slot : Word) (prev : Option Word)
  | transient (addr : Addr) (slot : Word) (prev : Option Word)
  | code      (hash : CodeHash) (prev : Option (List UInt8))

/-- Database paired with its LIFO undo log (`log` head is newest write). -/
structure JournaledDb where
  db  : DbState
  log : List UndoRecord

def JournaledDb.snapshot (j : JournaledDb) : Nat := j.log.length

def writeAccount (j : JournaledDb) (addr : Addr) (val : Option Account) : JournaledDb :=
  let prev := j.db.accounts addr
  let db' := { j.db with accounts := fun a => if a = addr then val else j.db.accounts a }
  { db := db', log := .account addr prev :: j.log }

def writeStorage (j : JournaledDb) (addr : Addr) (slot : Word) (val : Option Word) : JournaledDb :=
  let prev := j.db.storage addr slot
  let db' := { j.db with
    storage := fun a s => if a = addr ∧ s = slot then val else j.db.storage a s }
  { db := db', log := .storage addr slot prev :: j.log }

def writeTransient (j : JournaledDb) (addr : Addr) (slot : Word) (val : Option Word) : JournaledDb :=
  let prev := j.db.transient addr slot
  let db' := { j.db with
    transient := fun a s => if a = addr ∧ s = slot then val else j.db.transient a s }
  { db := db', log := .transient addr slot prev :: j.log }

def writeCode (j : JournaledDb) (hash : CodeHash) (bytes : Option (List UInt8)) : JournaledDb :=
  let prev := j.db.code hash
  let db' := { j.db with code := fun h => if h = hash then bytes else j.db.code h }
  { db := db', log := .code hash prev :: j.log }

/-- Apply one popped undo record to `db`. -/
def applyUndo (db : DbState) : UndoRecord → DbState
  | .account addr prev =>
    { db with accounts := fun a => if a = addr then prev else db.accounts a }
  | .storage addr slot prev =>
    { db with storage := fun a s => if a = addr ∧ s = slot then prev else db.storage a s }
  | .transient addr slot prev =>
    { db with transient := fun a s => if a = addr ∧ s = slot then prev else db.transient a s }
  | .code hash prev =>
    { db with code := fun h => if h = hash then prev else db.code h }

/-- Undo `n` most recent writes from the LIFO log. -/
def revertSteps : Nat → JournaledDb → JournaledDb
  | 0, j => j
  | _ + 1, { db, log := [] } => { db, log := [] }
  | n + 1, { db, log := rec :: rest } =>
    revertSteps n { db := applyUndo db rec, log := rest }

/-- Revert to a previously taken snapshot `snap = j0.snapshot`. -/
def revertTo (j : JournaledDb) (snap : Nat) : JournaledDb :=
  revertSteps (j.log.length - snap) j

/-- Single-write undo exactness for every write kind. -/
theorem undo_writeAccount (j : JournaledDb) (addr : Addr) (val : Option Account) :
    revertSteps 1 (writeAccount j addr val) = j := by
  cases j with | mk db log =>
  cases db with | mk acc sto tra cod =>
  simp only [writeAccount, revertSteps, applyUndo]
  congr 1; congr 1
  funext a
  by_cases h : a = addr <;> simp [h]

theorem undo_writeStorage (j : JournaledDb) (addr : Addr) (slot : Word) (val : Option Word) :
    revertSteps 1 (writeStorage j addr slot val) = j := by
  cases j with | mk db log =>
  cases db with | mk acc sto tra cod =>
  simp only [writeStorage, revertSteps, applyUndo]
  congr 1; congr 1
  funext a s
  by_cases h : a = addr ∧ s = slot <;> simp [h]

theorem undo_writeTransient (j : JournaledDb) (addr : Addr) (slot : Word) (val : Option Word) :
    revertSteps 1 (writeTransient j addr slot val) = j := by
  cases j with | mk db log =>
  cases db with | mk acc sto tra cod =>
  simp only [writeTransient, revertSteps, applyUndo]
  congr 1; congr 1
  funext a s
  by_cases h : a = addr ∧ s = slot <;> simp [h]

theorem undo_writeCode (j : JournaledDb) (hash : CodeHash) (bytes : Option (List UInt8)) :
    revertSteps 1 (writeCode j hash bytes) = j := by
  cases j with | mk db log =>
  cases db with | mk acc sto tra cod =>
  simp only [writeCode, revertSteps, applyUndo]
  congr 1; congr 1
  funext h
  by_cases heq : h = hash <;> simp [heq]

/-- Arbitrary write operation on `JournaledDb`. -/
inductive DbWrite where
  | account   (addr : Addr) (val : Option Account)
  | storage   (addr : Addr) (slot : Word) (val : Option Word)
  | transient (addr : Addr) (slot : Word) (val : Option Word)
  | code      (hash : CodeHash) (bytes : Option (List UInt8))

def applyWrite (j : JournaledDb) : DbWrite → JournaledDb
  | .account a v     => writeAccount j a v
  | .storage a s v   => writeStorage j a s v
  | .transient a s v => writeTransient j a s v
  | .code h b        => writeCode j h b

def applyWrites : List DbWrite → JournaledDb → JournaledDb
  | [], j => j
  | w :: ws, j => applyWrites ws (applyWrite j w)

theorem applyWrite_log_len (j : JournaledDb) (w : DbWrite) :
    (applyWrite j w).log.length = j.log.length + 1 := by
  cases w <;> rfl

theorem applyWrites_log_len (ws : List DbWrite) (j : JournaledDb) :
    (applyWrites ws j).log.length = j.log.length + ws.length := by
  induction ws generalizing j with
  | nil => simp [applyWrites]
  | cons w rest ih =>
    simp only [applyWrites, List.length_cons]
    rw [ih, applyWrite_log_len]
    omega

private theorem revertSteps_nil (n : Nat) (db : DbState) :
    revertSteps n { db, log := [] } = { db, log := [] } := by
  cases n <;> rfl

theorem revertSteps_add (m n : Nat) (j : JournaledDb) :
    revertSteps (m + n) j = revertSteps n (revertSteps m j) := by
  induction m generalizing j with
  | zero => simp [revertSteps]
  | succ k ih =>
    cases j with | mk db log =>
    cases log with
    | nil =>
      rw [revertSteps_nil, revertSteps_nil, revertSteps_nil]
    | cons r rs =>
      rw [Nat.succ_add]
      simp only [revertSteps]
      exact ih { db := applyUndo db r, log := rs }

theorem undo_applyWrite (j : JournaledDb) (w : DbWrite) :
    revertSteps 1 (applyWrite j w) = j := by
  cases w with
  | account a v     => exact undo_writeAccount j a v
  | storage a s v   => exact undo_writeStorage j a s v
  | transient a s v => exact undo_writeTransient j a s v
  | code h b        => exact undo_writeCode j h b

/-- **Master UndoLog Snapshot/Revert Atomicity Theorem**:
    For ANY initial journaled database `j` and ANY arbitrary sequence of writes `ws`
    (accounts, persistent storage, EIP-1153 transient storage, deployed code),
    reverting to `j.snapshot` restores the ENTIRE database and log bit-for-bit! -/
theorem undoLog_revert_exact (ws : List DbWrite) (j : JournaledDb) :
    revertTo (applyWrites ws j) j.snapshot = j := by
  unfold revertTo JournaledDb.snapshot
  rw [applyWrites_log_len]
  have hsub : j.log.length + ws.length - j.log.length = ws.length := by omega
  rw [hsub]
  clear hsub
  induction ws generalizing j with
  | nil => rfl
  | cons w rest ih =>
    simp only [applyWrites, List.length_cons]
    rw [revertSteps_add rest.length 1, ih (applyWrite j w), undo_applyWrite]

/-- **Nested Frame Revert Theorem**:
    If a parent frame executes `ws_outer`, takes an inner snapshot, executes `ws_inner`,
    and reverts the inner frame, the resulting state is identical to `applyWrites ws_outer j`.
    Reverting the outer frame then restores `j` bit-for-bit. -/
theorem nested_frame_revert_exact (ws_outer ws_inner : List DbWrite) (j : JournaledDb) :
    let j1 := applyWrites ws_outer j
    let j2 := applyWrites ws_inner j1
    revertTo j2 j1.snapshot = j1 ∧ revertTo (revertTo j2 j1.snapshot) j.snapshot = j := by
  constructor
  · exact undoLog_revert_exact ws_inner (applyWrites ws_outer j)
  · rw [undoLog_revert_exact ws_inner (applyWrites ws_outer j)]
    exact undoLog_revert_exact ws_outer j

-- ============================================================================
-- 2. SelfDestruct & AccessList Checkpoint/Revert (`self_destruct.zig`, `access_list.zig`)
-- ============================================================================

structure SdState where
  map : Addr → Option Addr
  log : List (Addr × Option Addr)

def sdMark (s : SdState) (contract recipient : Addr) : SdState :=
  { map := fun a => if a = contract then some recipient else s.map a
    log := (contract, s.map contract) :: s.log }

def sdRevertSteps : Nat → SdState → SdState
  | 0, s => s
  | _ + 1, { map, log := [] } => { map, log := [] }
  | n + 1, { map, log := (a, prev) :: rest } =>
    sdRevertSteps n { map := fun x => if x = a then prev else map x, log := rest }

def sdApplyMarks : List (Addr × Addr) → SdState → SdState
  | [], s => s
  | (c, r) :: rest, s => sdApplyMarks rest (sdMark s c r)

def sdRevertTo (s : SdState) (snap : Nat) : SdState :=
  sdRevertSteps (s.log.length - snap) s

theorem sd_mark_revert_exact (s : SdState) (c r : Addr) :
    sdRevertSteps 1 (sdMark s c r) = s := by
  cases s with | mk m l =>
  simp only [sdMark, sdRevertSteps]
  congr 1
  funext x
  by_cases h : x = c <;> simp [h]

private theorem sdRevertSteps_nil (n : Nat) (map : Addr → Option Addr) :
    sdRevertSteps n { map, log := [] } = { map, log := [] } := by
  cases n <;> rfl

theorem sdRevertSteps_add (m n : Nat) (s : SdState) :
    sdRevertSteps (m + n) s = sdRevertSteps n (sdRevertSteps m s) := by
  induction m generalizing s with
  | zero => simp [sdRevertSteps]
  | succ k ih =>
    cases s with | mk map log =>
    cases log with
    | nil => rw [sdRevertSteps_nil, sdRevertSteps_nil, sdRevertSteps_nil]
    | cons r rs =>
      rw [Nat.succ_add]
      simp only [sdRevertSteps]
      exact ih { map := fun x => if x = r.1 then r.2 else map x, log := rs }

theorem sdApplyMarks_log_len (marks : List (Addr × Addr)) (s : SdState) :
    (sdApplyMarks marks s).log.length = s.log.length + marks.length := by
  induction marks generalizing s with
  | nil => simp [sdApplyMarks]
  | cons cr rest ih =>
    simp only [sdApplyMarks, List.length_cons]
    rw [ih]
    change s.log.length + 1 + rest.length = s.log.length + (rest.length + 1)
    omega

/-- Multi-step `SelfDestruct` checkpoint/revert atomicity across arbitrary sequences
    of `SELFDESTRUCT` marks (including repeated beneficiary updates to the same contract). -/
theorem sd_marks_revert_exact (marks : List (Addr × Addr)) (s : SdState) :
    sdRevertTo (sdApplyMarks marks s) s.log.length = s := by
  unfold sdRevertTo
  rw [sdApplyMarks_log_len]
  have hsub : s.log.length + marks.length - s.log.length = marks.length := by omega
  rw [hsub]
  clear hsub
  induction marks generalizing s with
  | nil => rfl
  | cons cr rest ih =>
    rcases cr with ⟨c, r⟩
    simp only [sdApplyMarks, List.length_cons]
    rw [sdRevertSteps_add rest.length 1, ih (sdMark s c r), sd_mark_revert_exact]

structure AccessState where
  warmAddr : Addr → Bool
  warmSlot : Addr → Word → Bool
  addrLog  : List (Addr × Bool)
  slotLog  : List (Addr × Word × Bool)

def warmAddress (s : AccessState) (a : Addr) : AccessState × Nat :=
  let wasWarm := s.warmAddr a
  let gas := if wasWarm then 100 else 2600
  ({ s with
     warmAddr := fun x => if x = a then true else s.warmAddr x
     addrLog  := (a, wasWarm) :: s.addrLog }, gas)

def warmStorageSlot (s : AccessState) (a : Addr) (slot : Word) : AccessState × Nat :=
  let wasWarm := s.warmSlot a slot
  let gas := if wasWarm then 100 else 2100
  ({ s with
     warmSlot := fun x k => if x = a ∧ k = slot then true else s.warmSlot x k
     slotLog  := (a, slot, wasWarm) :: s.slotLog }, gas)

def revertWarmAddr1 (s : AccessState) : AccessState :=
  match s.addrLog with
  | [] => s
  | (a, prev) :: rest =>
    { s with warmAddr := fun x => if x = a then prev else s.warmAddr x, addrLog := rest }

def revertWarmSlot1 (s : AccessState) : AccessState :=
  match s.slotLog with
  | [] => s
  | (a, slot, prev) :: rest =>
    { s with
      warmSlot := fun x k => if x = a ∧ k = slot then prev else s.warmSlot x k
      slotLog  := rest }

def revertWarmAddrSteps : Nat → AccessState → AccessState
  | 0, s => s
  | n + 1, s => revertWarmAddrSteps n (revertWarmAddr1 s)

def revertWarmSlotSteps : Nat → AccessState → AccessState
  | 0, s => s
  | n + 1, s => revertWarmSlotSteps n (revertWarmSlot1 s)

inductive AccessOp where
  | addr (a : Addr)
  | slot (a : Addr) (k : Word)

def applyAccessOp (s : AccessState) : AccessOp → AccessState
  | .addr a   => (warmAddress s a).1
  | .slot a k => (warmStorageSlot s a k).1

def applyAccessOps : List AccessOp → AccessState → AccessState
  | [], s => s
  | op :: rest, s => applyAccessOps rest (applyAccessOp s op)

def revertAccessTo (s : AccessState) (addrSnap slotSnap : Nat) : AccessState :=
  revertWarmSlotSteps (s.slotLog.length - slotSnap)
    (revertWarmAddrSteps (s.addrLog.length - addrSnap) s)

theorem accessList_warmAddr_revert_exact (s : AccessState) (a : Addr) :
    revertWarmAddr1 (warmAddress s a).1 = s := by
  cases s with | mk wa ws al sl =>
  simp only [warmAddress, revertWarmAddr1]
  congr 1
  funext x
  by_cases h : x = a <;> simp [h]

theorem accessList_warmSlot_revert_exact (s : AccessState) (a : Addr) (slot : Word) :
    revertWarmSlot1 (warmStorageSlot s a slot).1 = s := by
  cases s with | mk wa ws al sl =>
  simp only [warmStorageSlot, revertWarmSlot1]
  congr 1
  funext x k
  by_cases h : x = a ∧ k = slot <;> simp [h]

theorem accessList_warmAddr_gas_bounds (s : AccessState) (a : Addr) :
    (warmAddress s a).2 = 100 ∨ (warmAddress s a).2 = 2600 := by
  unfold warmAddress
  cases s.warmAddr a <;> simp

theorem accessList_warmSlot_gas_bounds (s : AccessState) (a : Addr) (slot : Word) :
    (warmStorageSlot s a slot).2 = 100 ∨ (warmStorageSlot s a slot).2 = 2100 := by
  unfold warmStorageSlot
  cases s.warmSlot a slot <;> simp

private theorem revertWarmAddr1_comm_warmSlot (s : AccessState) (a : Addr) (slot : Word) :
    revertWarmAddr1 (warmStorageSlot s a slot).1 =
      (warmStorageSlot (revertWarmAddr1 s) a slot).1 := by
  cases s with | mk wa ws al sl =>
  cases al <;> rfl

private theorem revertWarmAddrSteps_add (m n : Nat) (s : AccessState) :
    revertWarmAddrSteps (m + n) s = revertWarmAddrSteps n (revertWarmAddrSteps m s) := by
  induction m generalizing s with
  | zero => simp [revertWarmAddrSteps]
  | succ k ih =>
    rw [Nat.succ_add]
    simp only [revertWarmAddrSteps]
    exact ih (revertWarmAddr1 s)

private theorem revertWarmSlotSteps_add (m n : Nat) (s : AccessState) :
    revertWarmSlotSteps (m + n) s = revertWarmSlotSteps n (revertWarmSlotSteps m s) := by
  induction m generalizing s with
  | zero => simp [revertWarmSlotSteps]
  | succ k ih =>
    rw [Nat.succ_add]
    simp only [revertWarmSlotSteps]
    exact ih (revertWarmSlot1 s)

private theorem revertWarmAddrSteps_comm_warmSlot (n : Nat) (s : AccessState) (a : Addr) (slot : Word) :
    revertWarmAddrSteps n (warmStorageSlot s a slot).1 =
      (warmStorageSlot (revertWarmAddrSteps n s) a slot).1 := by
  induction n generalizing s with
  | zero => rfl
  | succ k ih =>
    simp only [revertWarmAddrSteps]
    rw [revertWarmAddr1_comm_warmSlot, ih]

private theorem revertWarmAddr1_preserves_slotLog (s : AccessState) :
    (revertWarmAddr1 s).slotLog = s.slotLog := by
  cases s with | mk wa ws al sl =>
  cases al <;> rfl

private theorem revertWarmAddrSteps_preserves_slotLog (n : Nat) (s : AccessState) :
    (revertWarmAddrSteps n s).slotLog = s.slotLog := by
  induction n generalizing s with
  | zero => rfl
  | succ k ih =>
    simp only [revertWarmAddrSteps]
    rw [ih, revertWarmAddr1_preserves_slotLog]

private def countAddrOps : List AccessOp → Nat
  | [] => 0
  | .addr _ :: rest => countAddrOps rest + 1
  | .slot _ _ :: rest => countAddrOps rest

private def countSlotOps : List AccessOp → Nat
  | [] => 0
  | .addr _ :: rest => countSlotOps rest
  | .slot _ _ :: rest => countSlotOps rest + 1

private theorem applyAccessOps_log_lens (ops : List AccessOp) (s : AccessState) :
    (applyAccessOps ops s).addrLog.length = s.addrLog.length + countAddrOps ops ∧
    (applyAccessOps ops s).slotLog.length = s.slotLog.length + countSlotOps ops := by
  induction ops generalizing s with
  | nil => simp [applyAccessOps, countAddrOps, countSlotOps]
  | cons op rest ih =>
    cases op with
    | addr a =>
      have h := ih (warmAddress s a).1
      simp only [applyAccessOps, applyAccessOp, countAddrOps, countSlotOps]
      have ha : (warmAddress s a).1.addrLog.length = s.addrLog.length + 1 := rfl
      have hs : (warmAddress s a).1.slotLog.length = s.slotLog.length := rfl
      omega
    | slot a k =>
      have h := ih (warmStorageSlot s a k).1
      simp only [applyAccessOps, applyAccessOp, countAddrOps, countSlotOps]
      have ha : (warmStorageSlot s a k).1.addrLog.length = s.addrLog.length := rfl
      have hs : (warmStorageSlot s a k).1.slotLog.length = s.slotLog.length + 1 := rfl
      omega

/-- **Master EIP-2929 AccessList Checkpoint/Revert Atomicity Theorem**:
    For ANY initial `AccessState` and ANY arbitrary interleaved sequence of address and
    storage-slot warmings `ops`, reverting to `(s.addrLog.length, s.slotLog.length)` restores
    both warm sets and both undo logs bit-for-bit! -/
theorem accessList_revert_exact (ops : List AccessOp) (s : AccessState) :
    revertAccessTo (applyAccessOps ops s) s.addrLog.length s.slotLog.length = s := by
  unfold revertAccessTo
  obtain ⟨ha, hs⟩ := applyAccessOps_log_lens ops s
  rw [ha, hs]
  have hsubA : s.addrLog.length + countAddrOps ops - s.addrLog.length = countAddrOps ops := by omega
  have hsubS : s.slotLog.length + countSlotOps ops - s.slotLog.length = countSlotOps ops := by omega
  rw [hsubA, hsubS]
  clear ha hs hsubA hsubS
  induction ops generalizing s with
  | nil => rfl
  | cons op rest ih =>
    cases op with
    | addr a =>
      simp only [applyAccessOps, applyAccessOp, countAddrOps, countSlotOps]
      rw [revertWarmAddrSteps_add (countAddrOps rest) 1]
      have hrec := ih (warmAddress s a).1
      have hcomm : ∀ (m : Nat) (st : AccessState),
          revertWarmSlotSteps m (revertWarmAddr1 st) = revertWarmAddr1 (revertWarmSlotSteps m st) := by
        intro m
        induction m with
        | zero => intro _; rfl
        | succ k ihm =>
          intro st
          simp only [revertWarmSlotSteps]
          have h1 : revertWarmSlot1 (revertWarmAddr1 st) = revertWarmAddr1 (revertWarmSlot1 st) := by
            cases st with | mk wa ws al sl =>
            cases al <;> cases sl <;> rfl
          rw [h1, ihm]
      change revertWarmSlotSteps (countSlotOps rest) (revertWarmAddr1 (revertWarmAddrSteps (countAddrOps rest) _)) = s
      rw [hcomm, hrec, accessList_warmAddr_revert_exact]
    | slot a k =>
      simp only [applyAccessOps, applyAccessOp, countAddrOps, countSlotOps]
      rw [revertWarmSlotSteps_add (countSlotOps rest) 1]
      have hrec := ih (warmStorageSlot s a k).1
      change revertWarmSlot1 (revertWarmSlotSteps (countSlotOps rest) (revertWarmAddrSteps (countAddrOps rest) _)) = s
      rw [hrec, accessList_warmSlot_revert_exact]

-- ============================================================================
-- 3. EIP-2200 / EIP-3529 SSTORE Gas & Refund State Machine
-- ============================================================================

def gasSloadWarm : Nat := 100
def gasSloadCold : Nat := 2100
def gasSstoreSet : Nat := 20000
def gasSstoreReset : Nat := 2900
def gasSstoreStipend : Nat := 2300
def refundSstoreClear : Nat := 4800

structure SstoreOutcome where
  gasCost : Nat
  refundDelta : Int
  deriving DecidableEq

/-- Complete EIP-2200 + EIP-2929 + EIP-3529 `SSTORE` gas and refund calculation. -/
def sstoreCharge (orig curr newVal : Word) (isCold : Bool) (gasLeft : Nat) :
    Option SstoreOutcome :=
  if gasLeft ≤ gasSstoreStipend then none
  else
    let coldExtra := if isCold then gasSloadCold else 0
    if curr == newVal then
      some ⟨gasSloadWarm + coldExtra, 0⟩
    else if orig == curr then
      if orig == 0#256 then
        some ⟨gasSstoreSet + coldExtra, 0⟩
      else
        let r : Int := if newVal == 0#256 then refundSstoreClear else 0
        some ⟨gasSstoreReset + coldExtra, r⟩
    else
      let rClear : Int :=
        if orig != 0#256 then
          if curr == 0#256 then -(refundSstoreClear : Int)
          else if newVal == 0#256 then (refundSstoreClear : Int)
          else 0
        else 0
      let rRestore : Int :=
        if orig == newVal then
          if orig == 0#256 then (gasSstoreSet - gasSloadWarm : Int)
          else (gasSstoreReset - gasSloadWarm : Int)
        else 0
      some ⟨gasSloadWarm + coldExtra, rClear + rRestore⟩

/-- EIP-2200 stipend guard: `gasLeft ≤ 2300` always halts with OOG (reentrancy protection). -/
theorem sstore_stipend_guard (orig curr newVal : Word) (isCold : Bool) (gasLeft : Nat)
    (h : gasLeft ≤ 2300) :
    sstoreCharge orig curr newVal isCold gasLeft = none := by
  unfold sstoreCharge gasSstoreStipend
  simp [h]

/-- Every valid `SSTORE` charges between 100 and 22,100 gas (strictly bounded, zero overflow). -/
theorem sstore_gas_bounds (orig curr newVal : Word) (isCold : Bool) (gasLeft : Nat)
    (out : SstoreOutcome) (h : sstoreCharge orig curr newVal isCold gasLeft = some out) :
    100 ≤ out.gasCost ∧ out.gasCost ≤ 22100 := by
  unfold sstoreCharge gasSloadWarm gasSloadCold gasSstoreSet gasSstoreReset gasSstoreStipend at h
  by_cases hst : gasLeft ≤ 2300
  · simp [hst] at h
  · simp only [hst, ↓reduceIte] at h
    by_cases h1 : (curr == newVal) = true
    · simp only [h1, ↓reduceIte] at h; cases h; cases isCold <;> simp
    · simp only [h1] at h
      by_cases h2 : (orig == curr) = true
      · simp only [h2, ↓reduceIte] at h
        by_cases h3 : (orig == 0#256) = true
        · simp only [h3, ↓reduceIte] at h; cases h; cases isCold <;> simp
        · simp only [h3] at h; cases h; cases isCold <;> simp
      · simp only [h2] at h; cases h; cases isCold <;> simp

/-- Writing an unchanged value (`newVal == curr`) always yields zero refund delta. -/
theorem sstore_noop_zero_refund (orig curr : Word) (isCold : Bool) (gasLeft : Nat)
    (out : SstoreOutcome) (h : sstoreCharge orig curr curr isCold gasLeft = some out) :
    out.refundDelta = 0 := by
  unfold sstoreCharge gasSstoreStipend at h
  by_cases hst : gasLeft ≤ 2300
  · simp [hst] at h
  · simp only [hst, ↓reduceIte, beq_self_eq_true] at h
    cases h; rfl

/-- Exact EIP-2200 / EIP-3529 refund delta bounds: every valid `SSTORE` adjusts the
    refund counter by at least `-4800` (un-clearing a non-zero slot) and at most `+19900`
    (restoring an initially-zero slot back to zero). -/
theorem sstore_refund_bounds (orig curr newVal : Word) (isCold : Bool) (gasLeft : Nat)
    (out : SstoreOutcome) (h : sstoreCharge orig curr newVal isCold gasLeft = some out) :
    (-4800 : Int) ≤ out.refundDelta ∧ out.refundDelta ≤ 19900 := by
  unfold sstoreCharge gasSloadWarm gasSloadCold gasSstoreSet gasSstoreReset
    gasSstoreStipend refundSstoreClear at h
  by_cases hst : gasLeft ≤ 2300
  · simp [hst] at h
  · simp only [hst, ↓reduceIte] at h
    by_cases h1 : (curr == newVal) = true
    · simp only [h1, ↓reduceIte] at h; cases h; simp
    · simp only [h1] at h
      by_cases h2 : (orig == curr) = true
      · simp only [h2, ↓reduceIte] at h
        by_cases h3 : (orig == 0#256) = true
        · simp only [h3, ↓reduceIte] at h; cases h; simp
        · simp only [h3] at h; cases h
          by_cases h4 : (newVal == 0#256) = true <;> simp [h4]
      · simp only [h2] at h; cases h
        simp only [bne_iff_ne, ne_eq, beq_iff_eq]
        repeat split
        all_goals omega

/-- EIP-2200 zero-slot round-trip economic invariant: setting an initially-zero slot to a
    non-zero value `v` (20,000 gas on warm) and restoring it back to zero (100 gas, +19,900
    refund) yields exact net gas cost `200` (zero permanent state-creation surcharge). -/
theorem sstore_zero_set_then_restore_net_cost (v : Word) (gas1 gas2 : Nat)
    (hv : v ≠ 0#256) (hg1 : 2300 < gas1) (hg2 : 2300 < gas2) :
    ∃ o1 o2,
      sstoreCharge 0#256 0#256 v false gas1 = some o1 ∧
      sstoreCharge 0#256 v 0#256 false gas2 = some o2 ∧
      (o1.gasCost + o2.gasCost : Int) - (o1.refundDelta + o2.refundDelta) = 200 := by
  have hne : (0#256 == v) = false := beq_false_of_ne hv.symm
  have hne2 : (v == 0#256) = false := beq_false_of_ne hv
  have hst1 : ¬ gas1 ≤ 2300 := by omega
  have hst2 : ¬ gas2 ≤ 2300 := by omega
  refine ⟨⟨20000, 0⟩, ⟨100, 19900⟩, ?_, ?_, by decide⟩
  · unfold sstoreCharge gasSloadWarm gasSloadCold gasSstoreSet gasSstoreReset
      gasSstoreStipend refundSstoreClear
    simp [hst1, hne]
  · unfold sstoreCharge gasSloadWarm gasSloadCold gasSstoreSet gasSstoreReset
      gasSstoreStipend refundSstoreClear
    simp [hst2, hne, hne2]

/-- Anti-refund-farming invariant: clearing an initially non-zero slot (`+4800` refund) and
    subsequently writing a distinct non-zero value `v` (`-4800` refund) cancels the refund
    completely (`o1.refundDelta + o2.refundDelta = 0`). -/
theorem sstore_clear_then_dirty_cancels_refund (orig v : Word) (gas1 gas2 : Nat)
    (ho : orig ≠ 0#256) (hv : v ≠ 0#256) (hneq : orig ≠ v)
    (hg1 : 2300 < gas1) (hg2 : 2300 < gas2) :
    ∃ o1 o2,
      sstoreCharge orig orig 0#256 false gas1 = some o1 ∧
      sstoreCharge orig 0#256 v false gas2 = some o2 ∧
      o1.refundDelta + o2.refundDelta = 0 := by
  have hho : (orig == 0#256) = false := beq_false_of_ne ho
  have hhv : (0#256 == v) = false := beq_false_of_ne hv.symm
  have hhov : (orig == v) = false := beq_false_of_ne hneq
  have hst1 : ¬ gas1 ≤ 2300 := by omega
  have hst2 : ¬ gas2 ≤ 2300 := by omega
  refine ⟨⟨2900, 4800⟩, ⟨100, -4800⟩, ?_, ?_, by decide⟩
  · unfold sstoreCharge gasSloadWarm gasSloadCold gasSstoreSet gasSstoreReset
      gasSstoreStipend refundSstoreClear
    simp [hst1, hho]
  · unfold sstoreCharge gasSloadWarm gasSloadCold gasSstoreSet gasSstoreReset
      gasSstoreStipend refundSstoreClear
    simp [hst2, hho, hhv, hhov, ho]

/-- EIP-3529 refund cap: effective refund is at most `gasUsed / 5`, so at least 80% of
    `gasUsed` is always paid. -/
def effectiveRefund (gasUsed refundCounter : Nat) : Nat :=
  min refundCounter (gasUsed / 5)

theorem eip3529_refund_cap_bounds (gasUsed refundCounter : Nat) :
    effectiveRefund gasUsed refundCounter ≤ gasUsed / 5 ∧
    effectiveRefund gasUsed refundCounter ≤ gasUsed ∧
    5 * (gasUsed - effectiveRefund gasUsed refundCounter) ≥ 4 * gasUsed := by
  unfold effectiveRefund
  omega

-- ============================================================================
-- 4. EIP-6780 SELFDESTRUCT Balance Conservation
-- ============================================================================

/-- Transfer `selfBal` from `selfAddr` to `beneficiary` under EIP-6780:
    - If `beneficiary ≠ selfAddr`: `selfAddr` becomes 0 and `beneficiary` gains `selfBal`
      (total balance conserved regardless of `createdInSameTx`).
    - If `beneficiary = selfAddr` and `¬createdInSameTx`: balance is unchanged (conserved).
    - If `beneficiary = selfAddr` and `createdInSameTx`: `selfBal` is burned (account destroyed). -/
def selfDestructBalances (selfBal benBal : Nat) (sameAddr createdInSameTx : Bool) : Nat × Nat :=
  if !sameAddr then
    (0, benBal + selfBal)
  else if createdInSameTx then
    (0, 0)
  else
    (selfBal, selfBal)

theorem eip6780_selfdestruct_conserves_when_distinct (selfBal benBal : Nat) (created : Bool) :
    let (s', b') := selfDestructBalances selfBal benBal false created
    s' + b' = selfBal + benBal := by
  simp [selfDestructBalances, Nat.add_comm]

theorem eip6780_selfdestruct_preserves_existing_self (selfBal : Nat) :
    selfDestructBalances selfBal selfBal true false = (selfBal, selfBal) := by
  rfl

end GuillotineVerify.StatefulHost
