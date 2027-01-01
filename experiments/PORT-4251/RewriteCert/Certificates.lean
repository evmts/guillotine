import RewriteCert.Check

/-!
# Kernel-checked certificates

Each theorem below is what `rewrite-cert emit` prints for a pair. `decide +kernel` makes
the Lean kernel evaluate the checker, so these do not trust the compiled executable.
-/

namespace RewriteCert.Certificates
open GuillotineSpec

/-- `PUSH1 4 PUSH1 8 ADD` to `PUSH1 12`. -/
theorem const_fold : certify .cancun [0x60, 4, 0x60, 8, 0x01] [0x60, 12] = true := by
  decide +kernel

/-- `PUSH1 32 MUL` to `PUSH1 5 SHL`. -/
theorem mul_to_shl : certify .cancun [0x60, 32, 0x02] [0x60, 5, 0x1b] = true := by
  decide +kernel

/-- `DUP2 DUP2 ADD SWAP2 POP POP` to `ADD`: also needs less stack room. -/
theorem stack_shuffle :
    certify .cancun [0x81, 0x81, 0x01, 0x91, 0x50, 0x50] [0x01] = true := by
  decide +kernel

/-- `(a+b)^2 - (a-b)^2 = 4ab` over 256-bit words, input `[a, b]`. -/
theorem square_identity :
    certify .cancun
      [0x81, 0x81, 0x01, 0x80, 0x02, 0x91, 0x90, 0x03, 0x80, 0x02, 0x90, 0x03]
      [0x02, 0x60, 2, 0x1b] = true := by
  decide +kernel

/-- What a certificate means, spelled out for one pair. -/
theorem mul_to_shl_means (pre post : List Instr) (hpre : ∀ i ∈ pre, i.wf)
    (hpost : ∀ i ∈ post, i.wf) (r : List Nat)
    (hr : Bytecode.evalStraightLine .cancun
      (encode pre ++ [0x60, 32, 0x02].toByteArray ++ encode post) = some r) :
    Bytecode.evalStraightLine .cancun
      (encode pre ++ [0x60, 5, 0x1b].toByteArray ++ encode post) = some r :=
  certify_sound mul_to_shl pre post hpre hpost r hr

/-! Rejections: unsafe rewrites the checker must not accept. -/

/-- `DIV` by 3 is not `SHR 1`. -/
example : certify .cancun [0x60, 3, 0x90, 0x04] [0x60, 1, 0x1c] = false := by decide +kernel

/-- `PUSH1 0 POP` to nothing is safe; the reverse can overflow a full stack. -/
example : certify .cancun [0x60, 0, 0x50] [] = true := by decide +kernel
example : certify .cancun [] [0x60, 0, 0x50] = false := by decide +kernel

/-- `POP PUSH1 0` to `PUSH1 0 MUL`: equal values, but the latter overflows at depth 1024. -/
example : certify .cancun [0x50, 0x60, 0] [0x60, 0, 0x02] = false := by decide +kernel

/-- `PUSH0` does not exist before Shanghai. -/
example : certify .cancun [0x60, 0] [0x5f] = true := by decide +kernel
example : certify .merge [0x60, 0] [0x5f] = false := by decide +kernel

/-- A truncated PUSH would absorb the next instruction. -/
example : certify .cancun [0x60, 0] [0x60] = false := by decide +kernel

end RewriteCert.Certificates
