/-
  GuillotineEthLib.RefinementSpec

  Human-auditable connecting specification between:
    1. Guillotine's Zean-lifted non-JIT Zig 0.17.1 EVM (`src/core/verified_evm.zig`), and
    2. The canonical Ethereum Foundation Lean 4 EVM specification
       (`ethereum/EthLib`, `EthLib.Execution.Evm.Interpreter.step` at `Fork.fusaka`).

  Design goals for external Lean reviewers:
    - Small, transparent, self-contained (~170 LOC).
    - Zero hidden assumptions: every capacity bound (`gas < 2^64`, `memCap ≤ 0xFFFFFF`,
      `code.size < 2^32`, disjoint writable buffers) is stated explicitly as a field.
    - No intermediate handwritten EVM model: every outcome maps directly to
      `EthLib.Execution.Evm.step .fusaka`.
-/
import Compiler.ZigAir.Memory
import Compiler.ZigAir.MemoryByteArray
import EthLib.Execution.Evm.Interpreter

namespace GuillotineEthLib.RefinementSpec

open Compiler.ZigAir Compiler.ZigAir.Memory
open EthLib.Base (U256 byteAt)
open EthLib.Execution.Evm

/-- Register indices inside `regs: [*]u64` (must match `src/core/verified_evm.zig`). -/
abbrev regPc : Nat := 0
abbrev regSp : Nat := 1
abbrev regGas : Nat := 2
abbrev regMemLen : Nat := 3
abbrev regMemCap : Nat := 4
abbrev regCodeLen : Nat := 5
abbrev regCalldataLen : Nat := 6
abbrev regReturndataLen : Nat := 7
abbrev regOutOffset : Nat := 8
abbrev regOutSize : Nat := 9
abbrev regCount : Nat := 10

/-- Status codes returned by `verified_evm.evmStep` (must match `StepStatus` in Zig). -/
abbrev statusRunning : Nat := 0
abbrev statusStop : Nat := 1
abbrev statusRet : Nat := 2
abbrev statusRevert : Nat := 3
abbrev statusOutOfGas : Nat := 4
abbrev statusStackUnderflow : Nat := 5
abbrev statusStackOverflow : Nat := 6
abbrev statusInvalidJump : Nat := 7
abbrev statusInvalidOpcode : Nat := 8
abbrev statusOutOfBounds : Nat := 9
abbrev statusHostOp : Nat := 10
abbrev statusMemCapExceeded : Nat := 11

/-- Concrete Zig buffer base addresses passed to `verified_evm.evmStep` / `evmRun`. -/
structure FrameBuffers where
  regsAddr : Address
  stackAddr : Address
  memAddr : Address
  codeAddr : Address
  validJdAddr : Address
  calldataAddr : Address
  returndataAddr : Address
  memCap : Nat

/-- Element pointer helpers matching Zean's typed memory model (`u64` = 8B, `u256` = 32B, `u8` = 1B). -/
def regPtr (b : FrameBuffers) (i : Nat) : Value :=
  .pointer (.pointer true false (.scalar (.int false 64))) ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * i⟩

def stackPtr (b : FrameBuffers) (i : Nat) : Value :=
  .pointer (.pointer true false (.scalar (.int false 256))) ⟨b.stackAddr.allocation, b.stackAddr.offset + 32 * i⟩

def memBytePtr (b : FrameBuffers) (i : Nat) : Value :=
  .pointer (.pointer true false (.scalar (.int false 8))) ⟨b.memAddr.allocation, b.memAddr.offset + i⟩

def codeBytePtr (b : FrameBuffers) (i : Nat) : Value :=
  .pointer (.pointer false false (.scalar (.int false 8))) ⟨b.codeAddr.allocation, b.codeAddr.offset + i⟩

def jdBytePtr (b : FrameBuffers) (i : Nat) : Value :=
  .pointer (.pointer false false (.scalar (.int false 8))) ⟨b.validJdAddr.allocation, b.validJdAddr.offset + i⟩

def calldataBytePtr (b : FrameBuffers) (i : Nat) : Value :=
  .pointer (.pointer false false (.scalar (.int false 8))) ⟨b.calldataAddr.allocation, b.calldataAddr.offset + i⟩

def returndataBytePtr (b : FrameBuffers) (i : Nat) : Value :=
  .pointer (.pointer false false (.scalar (.int false 8))) ⟨b.returndataAddr.allocation, b.returndataAddr.offset + i⟩

/-- Exact set of Fusaka/Osaka opcodes delegated to the enclosing host `Evm`
    (state, environment, Keccak256, logs, calls, contract creation, selfdestruct).
    Must match `isHostOpcode` in `src/core/verified_evm.zig`. -/
def isHostByte (op : UInt8) : Bool :=
  let b := op.toNat
  b == 0x20 || (0x30 ≤ b && b ≤ 0x34) || (0x3a ≤ b && b ≤ 0x3c) || b == 0x3f ||
  (0x40 ≤ b && b ≤ 0x4a) || b == 0x54 || b == 0x55 || b == 0x5c || b == 0x5d ||
  (0xa0 ≤ b && b ≤ 0xa4) || b == 0xf0 || b == 0xf1 || b == 0xf2 || b == 0xf4 ||
  b == 0xf5 || b == 0xfa || b == 0xff

/-- The 7-element argument list passed to Zean-lifted `evm_step` / `evm_run`. -/
def stepArgs (b : FrameBuffers) : List Value :=
  [ .pointer (.pointer true true (.scalar (.int false 64))) b.regsAddr
  , .pointer (.pointer true true (.scalar (.int false 256))) b.stackAddr
  , .pointer (.pointer true true (.scalar (.int false 8))) b.memAddr
  , .pointer (.pointer false true (.scalar (.int false 8))) b.codeAddr
  , .pointer (.pointer false true (.scalar (.int false 8))) b.validJdAddr
  , .pointer (.pointer false true (.scalar (.int false 8))) b.calldataAddr
  , .pointer (.pointer false true (.scalar (.int false 8))) b.returndataAddr
  ]

/-- `mem[off .. off + sz)` in Zig memory equals the EthLib `ByteArray` `out`. -/
def MemSliceEq (s : State) (b : FrameBuffers) (off sz : Nat) (out : ByteArray) : Prop :=
  sz = out.size ∧
  ∀ i (_hi : i < out.size),
    Memory.load s (memBytePtr b (off + i)) = .ok (.scalar (.int false 8 (byteAt out i).toNat))

/-- Live writable typed array of `regCount = 10` `u64` registers at offset 0. -/
def RegsRegion (s : State) (addr : Address) : Prop :=
  addr.offset = 0 ∧
  ∃ cell, s.heap.lookup addr.allocation = some cell ∧
    cell.type = .array regCount (.scalar (.int false 64)) ∧ cell.writable = true

/-- Live writable typed array of `1024` `u256` stack words at offset 0. -/
def StackRegion (s : State) (addr : Address) : Prop :=
  addr.offset = 0 ∧
  ∃ cell, s.heap.lookup addr.allocation = some cell ∧
    cell.type = .array 1024 (.scalar (.int false 256)) ∧ cell.writable = true

/-- Observable caller-heap preservation: every allocation alive before the call is byte-for-byte
    identical after the call (temporary callee stack allocations were cleaned up). -/
def CallerHeapUnchanged (s s' : State) : Prop :=
  ∀ id < s.nextId, s'.heap.lookup id = s.heap.lookup id

/-- Core abstraction relation connecting a concrete Zean Zig memory state `s` and buffer layout `b`
    to a canonical `EthLib.Execution.Evm.Evm .fusaka Nat` frame `e`.

    Every explicit machine-word, buffer-region, and capacity assumption is visible here:
      1. `e.pc < 2^32`, `e.gas < 2^64`, `e.code.size ≤ 0xFFFFFF`, `e.message.data.size < 2^32`,
         `e.returnData.size < 2^32`.
      2. `e.memory.size % 32 = 0`, `e.memory.size ≤ b.memCap`, `b.memCap ≤ 0xFFFFFF`,
         `b.memCap % 32 = 0`.
      3. `e.validJumpDestinations = validJumpDestinations e.code`.
      4. Concrete typed memory regions exist for `regs[10]`, `stack[1024]`, `mem[memCap]`,
         `code[code.size]`, `validJd[code.size]`, `calldata[data.size]`, `returndata[rd.size]`,
         with pairwise disjoint mutable allocations and stack headroom `4096` bytes below
         `Memory.addressLimit`. -/
structure FrameRel (s : State) (b : FrameBuffers) (e : Evm .fusaka Nat) (headroom : Nat := 4096) : Prop where
  stateValid : s.valid = true
  addrPos : 0 < s.nextAddress
  addrHeadroom : s.nextAddress + headroom < Memory.addressLimit
  running : e.running = true
  noError : e.error = none
  noOutput : e.output = .empty
  -- Explicit machine-word & capacity bounds
  pcBound : e.pc < 2 ^ 32
  gasBound : e.gas < 2 ^ 64
  memAligned : e.memory.size % 32 = 0
  memLeCap : e.memory.size ≤ b.memCap
  memCapAligned : b.memCap % 32 = 0
  memCapLimit : b.memCap ≤ 0xFFFFFF
  codeBound : e.code.size ≤ 0xFFFFFF
  calldataBound : e.message.data.size < 2 ^ 32
  returndataBound : e.returnData.size < 2 ^ 32
  -- Live typed regions for all 7 caller buffers
  regsReg : RegsRegion s b.regsAddr
  stackReg : StackRegion s b.stackAddr
  memReg : ByteArray.Region s ⟨b.memAddr, b.memCap⟩ true
  codeReg : ByteArray.Region s ⟨b.codeAddr, e.code.size⟩ false
  jdReg : ByteArray.Region s ⟨b.validJdAddr, e.code.size⟩ false
  calldataReg : ByteArray.Region s ⟨b.calldataAddr, e.message.data.size⟩ false
  returndataReg : ByteArray.Region s ⟨b.returndataAddr, e.returnData.size⟩ false
  -- Disjointness of mutable allocations
  regsStackDisj : b.regsAddr.allocation ≠ b.stackAddr.allocation
  regsMemDisj : b.regsAddr.allocation ≠ b.memAddr.allocation
  stackMemDisj : b.stackAddr.allocation ≠ b.memAddr.allocation
  regsReadonlyDisj :
    b.regsAddr.allocation ≠ b.codeAddr.allocation ∧ b.regsAddr.allocation ≠ b.validJdAddr.allocation ∧
    b.regsAddr.allocation ≠ b.calldataAddr.allocation ∧ b.regsAddr.allocation ≠ b.returndataAddr.allocation
  stackReadonlyDisj :
    b.stackAddr.allocation ≠ b.codeAddr.allocation ∧ b.stackAddr.allocation ≠ b.validJdAddr.allocation ∧
    b.stackAddr.allocation ≠ b.calldataAddr.allocation ∧ b.stackAddr.allocation ≠ b.returndataAddr.allocation
  memReadonlyDisj :
    b.memAddr.allocation ≠ b.codeAddr.allocation ∧ b.memAddr.allocation ≠ b.validJdAddr.allocation ∧
    b.memAddr.allocation ≠ b.calldataAddr.allocation ∧ b.memAddr.allocation ≠ b.returndataAddr.allocation
  -- Exact register state correspondence
  pcEq : Memory.load s (regPtr b regPc) = .ok (.scalar (.int false 64 e.pc))
  spEq : Memory.load s (regPtr b regSp) = .ok (.scalar (.int false 64 e.stack.val.length))
  gasEq : Memory.load s (regPtr b regGas) = .ok (.scalar (.int false 64 e.gas))
  memLenEq : Memory.load s (regPtr b regMemLen) = .ok (.scalar (.int false 64 e.memory.size))
  memCapEq : Memory.load s (regPtr b regMemCap) = .ok (.scalar (.int false 64 b.memCap))
  codeLenEq : Memory.load s (regPtr b regCodeLen) = .ok (.scalar (.int false 64 e.code.size))
  calldataLenEq : Memory.load s (regPtr b regCalldataLen) = .ok (.scalar (.int false 64 e.message.data.size))
  returndataLenEq : Memory.load s (regPtr b regReturndataLen) = .ok (.scalar (.int false 64 e.returnData.size))
  -- Exact LIFO stack correspondence: Zig `stack[sp - 1 - i]` = EthLib `e.stack.val[i]`
  stackEq : ∀ i (hi : i < e.stack.val.length),
    Memory.load s (stackPtr b (e.stack.val.length - 1 - i)) =
      .ok (.scalar (.int false 256 (e.stack.val[i]).toNat))
  -- Exact memory byte correspondence
  memEq : ∀ i (_hi : i < e.memory.size),
    Memory.load s (memBytePtr b i) = .ok (.scalar (.int false 8 (byteAt e.memory i).toNat))
  -- Exact bytecode & JUMPDEST bitmap correspondence
  jdConsistent : e.validJumpDestinations = validJumpDestinations e.code
  codeEq : ∀ i (_hi : i < e.code.size),
    Memory.load s (codeBytePtr b i) = .ok (.scalar (.int false 8 (byteAt e.code i).toNat))
  jdEq : ∀ i (_hi : i < e.code.size),
    Memory.load s (jdBytePtr b i) =
      .ok (.scalar (.int false 8 (if isValidJumpDest e.validJumpDestinations i then 1 else 0)))
  -- Exact calldata & returndata correspondence
  calldataEq : ∀ i (_hi : i < e.message.data.size),
    Memory.load s (calldataBytePtr b i) = .ok (.scalar (.int false 8 (byteAt e.message.data i).toNat))
  returndataEq : ∀ i (_hi : i < e.returnData.size),
    Memory.load s (returndataBytePtr b i) = .ok (.scalar (.int false 8 (byteAt e.returnData i).toNat))

/-- Exact bijection between Zig's exceptional-halt status codes (`4..9`) and
    `EthLib.Execution.Evm.EvmError` constructors. -/
def ExceptionalStatusMatches (status : Nat) (err : EvmError) : Prop :=
  match err with
  | .outOfGas              => status = statusOutOfGas
  | .stackUnderflow        => status = statusStackUnderflow
  | .stackOverflow         => status = statusStackOverflow
  | .invalidJumpDest _     => status = statusInvalidJump
  | .invalidOpcode _       => status = statusInvalidOpcode
  | .outOfBoundsRead _ _ _ => status = statusOutOfBounds
  | _                      => False

/-- Memory ranges `(offset, size)` accessed by an in-kernel memory-expanding opcode,
    or `none` if the current instruction is not one of the 9 in-kernel memory opcodes
    (or lacks its required stack operands). -/
def inKernelMemRanges (e : Evm .fusaka Nat) : Option (List (U256 × U256)) :=
  if e.pc < e.code.size then
    match (byteAt e.code e.pc).toNat, e.stack.val with
    | 0x51, start :: _             => some [(start, 32)]
    | 0x52, start :: _ :: _        => some [(start, 32)]
    | 0x53, start :: _ :: _        => some [(start, 1)]
    | 0x5e, dst :: src :: len :: _ => some [(src, len), (dst, len)]
    | 0xf3, start :: size :: _     => some [(start, size)]
    | 0xfd, start :: size :: _     => some [(start, size)]
    | 0x37, dst :: _ :: size :: _  => some [(dst, size)]
    | 0x39, dst :: _ :: size :: _  => some [(dst, size)]
    | 0x3e, dst :: _ :: size :: _  => some [(dst, size)]
    | _, _                         => none
  else none

/-- Non-vacuous guard for `statusMemCapExceeded`: the current instruction is one of the
    9 in-kernel memory-expanding opcodes and EthLib's own `extendMemory` strictly exceeds `cap`. -/
def MemNeedsGrowth (e : Evm .fusaka Nat) (cap : Nat) : Prop :=
  ∃ ranges, inKernelMemRanges e = some ranges ∧
    cap < e.memory.size + (extendMemory e.memory.size ranges).expandBy

/-- Step-outcome relation linking a Zean-lifted Zig `evmStep` return `(status, s')`
    directly to `EthLib.Execution.Evm.step .fusaka e`.

    Every one of the 12 status codes `0..11` has an exact, non-vacuous specification:
    - `0..3`: exact normal step, `STOP`, `RETURN`, `REVERT` match against `EthLib.step .fusaka`.
    - `4..9`: exact 1-to-1 `ExceptionalStatusMatches` bijection with `EthLib.EvmError` and gas = 0.
    - `10`: exact host-opcode yield (`isHostByte (byteAt e.code e.pc) = true`), caller heap unchanged.
    - `11`: exact memory-capacity yield (`MemNeedsGrowth e b.memCap`), caller heap unchanged. -/
def StepOutcomeRel (s s' : State) (b : FrameBuffers) (status : Nat) (e : Evm .fusaka Nat)
    (headroom : Nat := 4096) : Prop :=
  if status = statusRunning then
    ∃ e', EthLib.Execution.Evm.step .fusaka e = .ok (.next e') ∧ FrameRel s' b e' headroom
  else if status = statusStop then
    ∃ e', EthLib.Execution.Evm.step .fusaka e = .ok (.next e') ∧
      e'.running = false ∧ e'.error = none ∧ e'.output = .empty ∧
      Memory.load s' (regPtr b regGas) = .ok (.scalar (.int false 64 e'.gas))
  else if status = statusRet then
    ∃ (e' : Evm .fusaka Nat) (off sz : Nat), EthLib.Execution.Evm.step .fusaka e = .ok (.next e') ∧
      e'.running = false ∧ e'.error = none ∧
      Memory.load s' (regPtr b regGas) = .ok (.scalar (.int false 64 e'.gas)) ∧
      Memory.load s' (regPtr b regOutOffset) = .ok (.scalar (.int false 64 off)) ∧
      Memory.load s' (regPtr b regOutSize) = .ok (.scalar (.int false 64 sz)) ∧
      MemSliceEq s' b off sz e'.output
  else if status = statusRevert then
    ∃ (e' : Evm .fusaka Nat) (off sz : Nat), EthLib.Execution.Evm.step .fusaka e = .ok (.next e') ∧
      e'.running = false ∧ e'.error = some .revert ∧
      Memory.load s' (regPtr b regGas) = .ok (.scalar (.int false 64 e'.gas)) ∧
      Memory.load s' (regPtr b regOutOffset) = .ok (.scalar (.int false 64 off)) ∧
      Memory.load s' (regPtr b regOutSize) = .ok (.scalar (.int false 64 sz)) ∧
      MemSliceEq s' b off sz e'.output
  else if status = statusHostOp then
    e.pc < e.code.size ∧ isHostByte (byteAt e.code e.pc) = true ∧
      FrameRel s' b e headroom ∧ CallerHeapUnchanged s s'
  else if status = statusMemCapExceeded then
    MemNeedsGrowth e b.memCap ∧ FrameRel s' b e headroom ∧ CallerHeapUnchanged s s'
  else
    -- Exceptional halt (`out_of_gas`, `stack_underflow`, `stack_overflow`,
    -- `invalid_jump`, `invalid_opcode`, `out_of_bounds` for `RETURNDATACOPY`):
    -- exact 1-to-1 match with `EthLib.Execution.Evm.step .fusaka e = .error err` and gas = 0.
    (∃ err, EthLib.Execution.Evm.step .fusaka e = .error err ∧ ¬ err.aborts ∧
      ExceptionalStatusMatches status err) ∧
    Memory.load s' (regPtr b regGas) = .ok (.scalar (.int false 64 0))

end GuillotineEthLib.RefinementSpec
