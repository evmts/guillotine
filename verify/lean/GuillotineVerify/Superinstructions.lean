import Std.Tactic.BVDecide
import GuillotineVerify.Fusions

namespace GuillotineVerify.Superinstructions

open GuillotineVerify.Fusions

abbrev Word := BitVec 256

inductive Cmp where
  | eq | lt | gt

def Cmp.eval (op : Cmp) (top second : Word) : Bool :=
  match op with
  | .eq => top == second
  | .lt => top < second
  | .gt => second < top

def cmpWord (op : Cmp) (top second : Word) : Word :=
  if op.eval top second then 1#256 else 0#256

def evmDiv (a b : Word) : Word :=
  if b == 0#256 then 0#256 else a / b

def evmShl8 (shift : BitVec 8) (val : Word) : Word :=
  val <<< shift.toNat

def evmShr8 (shift : BitVec 8) (val : Word) : Word :=
  val >>> shift.toNat

inductive ExtOp where
  | push (v : Word)
  | cmp (op : Cmp)
  | jumpi
  | div
  | shl8 (shift : BitVec 8)
  | shr8 (shift : BitVec 8)
  | iszero

def extStep (op : ExtOp) (s : State) : Except Fault State :=
  match op, s.stack with
  | .push v, _ => push s v
  | .cmp c, a :: b :: tail => .ok { s with stack := cmpWord c a b :: tail }
  | .jumpi, dest :: cond :: tail => jump { s with stack := tail } dest (cond != 0#256)
  | .div, a :: b :: tail => .ok { s with stack := evmDiv a b :: tail }
  | .shl8 sh, v :: tail => .ok { s with stack := evmShl8 sh v :: tail }
  | .shr8 sh, v :: tail => .ok { s with stack := evmShr8 sh v :: tail }
  | .iszero, a :: tail => .ok { s with stack := (if a == 0#256 then 1#256 else 0#256) :: tail }
  | _, _ => .error .StackUnderflow

def execExtSeq : List ExtOp → State → Except Fault State
  | [], s => .ok s
  | op :: ops, s => match extStep op s with
    | .error e => .error e
    | .ok next => execExtSeq ops next

inductive ExtFusion where
  | cmpPushJumpi (op : Cmp) (target : Word)
  | pushDiv (v : Word)
  | pushShl8 (shift : BitVec 8)
  | pushShr8 (shift : BitVec 8)
  | eqIsZero

def ExtFusion.ops : ExtFusion → List ExtOp
  | .cmpPushJumpi op target => [.cmp op, .push target, .jumpi]
  | .pushDiv v => [.push v, .div]
  | .pushShl8 sh => [.shl8 sh]
  | .pushShr8 sh => [.shr8 sh]
  | .eqIsZero => [.cmp .eq, .iszero]

def execExtFused (f : ExtFusion) (s : State) : Except Fault State :=
  match f, s.stack with
  | .cmpPushJumpi op dest, a :: b :: tail =>
    if s.capacity ≤ tail.length + 1 then .error .StackOverflow
    else jump { s with stack := tail } dest (op.eval a b)
  | .pushDiv v, stack =>
    if s.capacity ≤ stack.length then .error .StackOverflow
    else match stack with
      | [] => .error .StackUnderflow
      | b :: tail => .ok { s with stack := evmDiv v b :: tail }
  | .pushShl8 sh, v :: tail => .ok { s with stack := evmShl8 sh v :: tail }
  | .pushShr8 sh, v :: tail => .ok { s with stack := evmShr8 sh v :: tail }
  | .eqIsZero, a :: b :: tail =>
    .ok { s with stack := (if a == b then 0#256 else 1#256) :: tail }
  | _, _ => .error .StackUnderflow

theorem execExtFused_eq_execExtSeq (f : ExtFusion) (s : State) :
    execExtFused f s = execExtSeq f.ops s := by
  obtain ⟨stack, cap, valid, target⟩ := s
  cases f with
  | cmpPushJumpi op dest =>
    cases stack with
    | nil => rfl
    | cons a tail =>
      cases tail with
      | nil => rfl
      | cons b rest =>
        by_cases full : cap ≤ rest.length + 1
        · simp [ExtFusion.ops, execExtFused, execExtSeq, extStep, push, full]
        · cases h : op.eval a b <;> by_cases ok : valid dest = true <;>
            simp [ExtFusion.ops, execExtFused, execExtSeq, extStep, push, jump, cmpWord, full, h, ok]
  | pushDiv v =>
    cases stack with
    | nil =>
      by_cases full : cap ≤ 0 <;> simp [ExtFusion.ops, execExtFused, execExtSeq, extStep, push, full]
    | cons b tail =>
      by_cases full : cap ≤ tail.length + 1 <;>
        simp [ExtFusion.ops, execExtFused, execExtSeq, extStep, push, full]
  | pushShl8 sh =>
    cases stack <;> rfl
  | pushShr8 sh =>
    cases stack <;> rfl
  | eqIsZero =>
    cases stack with
    | nil => rfl
    | cons a tail =>
      cases tail with
      | nil => rfl
      | cons b rest =>
        by_cases h : a == b <;>
          simp [ExtFusion.ops, execExtFused, execExtSeq, extStep, cmpWord, Cmp.eval, h]

theorem eq_push_jumpi_sound (dest : Word) (s : State) :
    execExtFused (.cmpPushJumpi .eq dest) s = execExtSeq [.cmp .eq, .push dest, .jumpi] s :=
  execExtFused_eq_execExtSeq _ _

theorem lt_push_jumpi_sound (dest : Word) (s : State) :
    execExtFused (.cmpPushJumpi .lt dest) s = execExtSeq [.cmp .lt, .push dest, .jumpi] s :=
  execExtFused_eq_execExtSeq _ _

theorem gt_push_jumpi_sound (dest : Word) (s : State) :
    execExtFused (.cmpPushJumpi .gt dest) s = execExtSeq [.cmp .gt, .push dest, .jumpi] s :=
  execExtFused_eq_execExtSeq _ _

theorem push_div_sound (v : Word) (s : State) :
    execExtFused (.pushDiv v) s = execExtSeq [.push v, .div] s :=
  execExtFused_eq_execExtSeq _ _

theorem eq_iszero_sound (s : State) :
    execExtFused .eqIsZero s = execExtSeq [.cmp .eq, .iszero] s :=
  execExtFused_eq_execExtSeq _ _

end GuillotineVerify.Superinstructions
