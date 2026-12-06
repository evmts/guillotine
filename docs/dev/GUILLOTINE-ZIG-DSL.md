# Guillotine Zig DSL (`0.17.1-guillotine`)

> **Experimental branch (`exp/guillotine-zig-dsl`)** — built on the minimal Zig `0.17.1` compiler fork [`evmts/guillotine-zig`](https://github.com/evmts/guillotine-zig) (branch `guillotine-dsl`).

## Thesis (Inspired by VibeLang)

General-purpose languages force mission-critical, domain-specific codebases to pay three recurring taxes on every file:

1. **Token & boilerplate tax**: Guillotine's register-passing `preserve_none` tail-call interpreter repeated the same 11-line ABI signature, `StackView.init`, `N.before`, `N.next`, `N.exit`, `N.outlined` tail-call, and `chargeGasChecked` ceremony across dozens of opcode and fusion handlers.
2. **Externalized safety invariants**: Opcode stack-effect parity against `OPCODE_INFO`, domain value invariants (memory bounds, byte indices, stack depths), and TigerStyle bans (`@panic`, `unreachable`, `catch {}`, `std.debug.assert`) lived in prose comments, tests, or out-of-band Python scripts rather than the compiler itself.
3. **Proof-source translation gap**: Formal verification for hot-path kernels (`src/core/verified_ops.zig`, `src/instructions/fused_limb_ops.zig`) required maintaining ~120k tokens of separate Python SMT builders (`verify/smt/run_smt_suite.py`) and source hashes (`model_pins.json`) that could drift from the Zig code.

Following the [VibeLang](https://github.com/smithersai/vibelang) thesis—*"treat the language as part of the codebase via a minimal, upstream-mergeable compiler fork"*—**Guillotine Zig DSL** adds five contextual, zero-runtime-cost language constructs behind a **+68 / -5 line seam** across 4 upstream Zig `0.17.1` files. Pure Zig files bypass the lowerer with zero allocations; DSL files lower deterministically with **1-to-1 line preservation** before `std.zig.Ast.parse`, so every compiler error, stack trace, and `@src().line` points to the exact original line.

---

## Minimal Compiler Fork Architecture (`evmts/guillotine-zig`)

| Upstream file | Diff vs `upstream-0.17.1` | Responsibility |
| --- | ---: | --- |
| `src/Zcu/PerThread.zig` | `+17 / -3` | Invoke `guillotine.maybeLower` before `Ast.parse` |
| `src/main.zig` | `+26 / -2` | Hook `ast-check`; register `zig verify`, `zig dsl-expand`, `zig dsl-check` |
| `src/fmt.zig` | `+20 / -0` | Preserve DSL files untouched (with optional `--ast-check` validation) |
| `build.zig` | `+10 / -0` | Register `zig build test-guillotine-dsl` test suite |
| **Upstream seam total** | **`+68 / -5`** | **4 upstream files touched** |
| `src/guillotine/{root,lower,tigerstyle,smt_verify}.zig` | isolated module | Line-preserving lowerer, TigerStyle scanner, native SMT-LIB2 + LLVM IR verifier |

Build from a fresh GitHub clone on Linux/Cloudflare:
```bash
./scripts/build-guillotine-zig.sh --prefix /tmp/gzig --optimize ReleaseFast
```

---

## Language Constructs

### 1. Declarative `opcode` Handlers (with Comptime `OPCODE_INFO` Verification)

Every `opcode` declaration expands to the exact `preserve_none` 8-parameter ABI, emits `N.before` / `N.next` / `N.exit` / `N.jump`, and injects a compile-time `FrameType.verifyOpcodeStackEffect(.OP, inputs, outputs)` check against `OPCODE_INFO`:

```zig
// Expression form (Form A) — replaces 20+ lines of ABI/dispatch ceremony
pub opcode add(.ADD) |top, second| => top +% second;
pub opcode lt(.LT) |top, second| => @intFromBool(top < second);
pub opcode iszero(.ISZERO) |value| => @intFromBool(value == 0);

// Value block + outlined slow path + contextual charge_gas / tailcall (Forms B & C)
pub opcode exp(.EXP) |base, exponent| -> WordType {
    if (exponent == 0) return 1;
    const byte_len = verified_ops.expGasByteLenFast(exponent);
    charge_gas(@as(u64, byte_len) * FrameType.config.hardfork.expByteGas());
    if (base <= std.math.maxInt(u64) and exponent <= std.math.maxInt(u64)) {
        @branchHint(.likely);
        return expU64(@truncate(base), @truncate(exponent));
    }
    tailcall exp_wide;
}
opcode exp_wide(.EXP, .outlined) |base, exponent| => verified_ops.expBySquaring(base, exponent);

// Void / consuming (Form D) and Raw escape hatch (Form E)
pub opcode pop(.POP) |_| -> void {}
pub opcode clz(.CLZ, .raw) { ... }
```

### 2. Declarative `fusion` Handlers (Including Register-Only `Limbs` Fusions)

```zig
pub fusion push_add_inline(.PUSH_ADD_INLINE) |push_value: u64, top| => push_value +% top;
pub fusion push_div_inline(.PUSH_DIV_INLINE) |dividend: u64, divisor|
    => verified_ops.pushDivU64(dividend, divisor);

// Register-only Limbs fusion: operates directly on t0..t3 via N.nextLimbs, zero StackView spills
pub fusion and_mask160(.PUSH_AND_MASK_160) |limbs: Limbs|
    => fused_limb_ops.maskAddressLimbs(limbs);
```

### 3. Nominal & Refined `brand` Types

Zero-overhead nominal wrapper structs (`struct { raw: Base, ... }`) supporting any Zig type (including `u256`), with checked constructors (`make`, `is`, `makeUnchecked`, `unwrap`) and automatic SMT domain assumptions in `zig verify`:

```zig
pub brand GasCost = u64;
pub brand MemOffset = u32 where (off) => off <= 0xFFFFFF;
pub brand ByteIndex = u8 where (idx) => idx < 32;
pub brand StackDepth = u16 where (depth) => depth <= 1024;
```

### 4. Embedded Formal Verification (`spec fn`, `requires`, `ensures`, `refines`, `theorem`)

Contracts are typechecked by Zig's Sema via an erased runtime-false anchor (verified to produce identical `-OReleaseFast` assembly) and directly discharged by `zig verify` over SMT-LIB2 bitvectors (`Z3` / `Bitwuzla`), with automatic C-ABI harness generation (`--emit-ir-harness`) for compiled `-OReleaseFast` LLVM IR poison/UB equivalence verification:

```zig
pub spec inline fn signextendRef(ext: u256, value: u256) u256 { ... }

pub inline fn signextendFast(ext: u256, value: u256) u256
    refines signextendRef
{
    if (ext >= 31) return value;
    const byte_index: u8 = @truncate(ext);
    const shift: u8 = 248 - (byte_index << 3);
    const signed: i256 = @bitCast(value << shift);
    return @bitCast(signed >> shift);
}

theorem shlLimbs_exact(word: u256, shift: u8) {
    assert(fromLimbs(shlLimbs(toLimbs(word), shift)) == word << shift);
}
```

### 5. Compiler-Native TigerStyle (`// @guillotine-strict` & `zig dsl-check`)

Any file opting into `// @guillotine-strict` enforces Guillotine's safety bans (`@panic`, `unreachable`, `std.debug.assert`, `std.debug.print`, silent `catch {}` / `catch null` / `catch &.{}`, `error.NotImplemented`) directly inside the compiler frontend (skipping `test` blocks and respecting `// @allow-tigerstyle`).

---

## Measured Results (`exp/guillotine-zig-dsl` vs `main`)

### Token & Line Reduction (`o200k_base`, production code)

Reproduce with `uv run --with tiktoken python3 scripts/dsl-token-benchmark.py`:

| File | Base Prod Tokens | DSL Prod Tokens | Prod Delta | Code-Only Delta | Prod Lines | DSL Decls |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `src/instructions/handlers_arithmetic.zig` | 6,382 | 3,286 | **-48.5%** | **-63.2%** | 599 → 243 | 19 `opcode` |
| `src/instructions/handlers_comparison.zig` | 1,550 | 574 | **-63.0%** | **-77.5%** | 150 → 48 | 6 `opcode` |
| `src/instructions/handlers_bitwise.zig` | 2,162 | 923 | **-57.3%** | **-74.8%** | 213 → 76 | 9 `opcode` |
| `src/instructions/handlers_stack.zig` | 1,721 | 1,520 | -11.7% | -17.0% | 159 → 136 | 2 `opcode` |
| `src/instructions/handlers_jump.zig` | 2,867 | 2,704 | -5.7% | -14.3% | 242 → 223 | 3 `opcode` |
| `src/instructions/handlers_arithmetic_synthetic.zig` | 2,019 | 1,403 | **-30.5%** | **-45.6%** | 173 → 111 | 4 `fusion` |
| `src/instructions/handlers_bitwise_synthetic.zig` | 2,301 | 1,303 | **-43.4%** | **-57.4%** | 202 → 99 | 6 `fusion` |
| `src/instructions/handlers_jump_synthetic.zig` | 1,146 | 775 | **-32.4%** | **-51.2%** | 104 → 64 | 4 `fusion` |
| `src/instructions/handlers_memory_synthetic.zig` | 3,671 | 3,245 | -11.6% | -17.1% | 331 → 286 | 5 `fusion` |
| `src/instructions/handlers_advanced_synthetic.zig` | 1,915 | 1,753 | -8.5% | -19.5% | 145 → 127 | 2 `fusion` |
| **Handlers subtotal (10 files, 60 DSL decls)** | **25,734** | **17,486** | **-32.1%** | **-45.2%** | **2,318 → 1,413** | **39o / 21f** |
| `src/core/verified_ops.zig` (+108 proofs, 4 brands) | 9,192 | 11,287 | +22.8% | +39.5% | 746 → 930 | contracts + theorems |
| `src/instructions/fused_limb_ops.zig` (+10 proofs) | 1,412 | 1,592 | +12.7% | +21.3% | 104 → 123 | 5 limb theorems |

Boilerplate eliminated across the 10 handler files:
- `callconv(handler_abi.handler_cc)`: **68 → 8** (`-88.2%`; only comptime-generic factories remain)
- `StackView.init`: **71 → 8** (`-88.7%`)
- `N.before(`: **57 → 15** (`-73.7%`)
- `N.next(`: **66 → 14** (`-78.8%`)

### Formal Verification & Test Suite Results (Cloudflare Containers, `0.17.1-guillotine`)

- **`zig dsl-check src/instructions/ src/frame/frame.zig src/core/verified_ops.zig`**: 0 errors.
- **`zig verify` (Z3 5.5.0)**: **118 / 118 SMT obligations PROVED** (108 in `verified_ops.zig` + 10 in `fused_limb_ops.zig`, including all 5 full-256-bit fused-limb theorems), **0 failed, 0 vacuous, 0 unsupported**.
- **`verify/llvm/llvm_ir_verify.py`** on auto-emitted `-OReleaseFast` LLVM IR: **17 / 17** branch pairs (**25 / 25** with alias resolution) **PROVED equivalent and poison-free**.
- **Compiler & EVM tests**:
  - `zig build test-guillotine-dsl` (compiler fork): 100% pass.
  - `zig build test-unit`: 100% pass.
  - `zig build test-fusions`: 100% pass.
  - `zig build test-opcodes -Dopcode-suite=<core|stack_system|forks|gas|regressions>`: **1,457 / 1,457 tests pass** across all 5 shards.
