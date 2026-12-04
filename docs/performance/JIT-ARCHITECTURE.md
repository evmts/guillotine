# Native Direct JIT Architecture Spec (Tier 2)

> **Status:** Implemented on `main` (AArch64 & x86_64 backends wired into `Evm` via `EvmConfig.enable_jit`, C ABI v4 `guillotine_evm_create_with_options`, and `@tevm/guillotine` `{ enableJit: true }`)
> **Scope:** `src/jit/`, `src/evm.zig`, `src/evm_config.zig`, `bench/compare/runners/guillotine/main.zig`, `test/jit/`

---

## 1. Strategic Advantage: Sub-Millisecond Native Compilation

LLVM-based EVM JITs (`evm2-jit` on LLVM 23, `revmc` on LLVM 22) deliver fast warm execution (`2–8×` over interpreters), **but pay `20 ms – 8.5 seconds` of compile latency per contract** (`seaport`: `8.53 s` on `evm2-jit`, `2.44 s` on `revmc`; `uniswap_v3_pool`: `3.33 s` / `1.54 s`; `snailtracer`: `1.94 s` / `6.57 s`).

Guillotine's `src/jit/` compiles EVM bytecode **directly to native AArch64 and x86_64 machine code with zero external compiler dependencies** in **`5.5 µs – 1.1 ms`** (`1,000×–13,000×` faster compilation than LLVM 22/23), making live on-demand JIT viable even inside block replay and RPC nodes.

### Historical Baseline Limitations (as of `50ea8e23`, now resolved on `main`)
The four limitations below motivated this specification and have all been implemented on `main` (verified in `src/jit/evm_bridge.zig`, `src/jit/host_trampolines.zig`, `src/jit/vstack.zig`, `src/jit/fast_paths.zig`, `src/jit/x86_64_codegen.zig`, and `src/jit/x86_64_lower.zig`):
1. Wired into `Evm` via `EvmConfig.enable_jit`, `jit_hot_threshold`, and `jit_cache_capacity` (as well as C ABI v4 and `@tevm/guillotine`).
2. Full stateful EVM coverage via `src/jit/host_trampolines.zig` (`SLOAD`/`SSTORE`, `TLOAD`/`TSTORE`, `CALL*`, `LOG*`, `CREATE*`, `SELFDESTRUCT`, env/block opcodes).
3. Intra-block virtual register stack (`vstack.zig`), 64-bit narrow-word fast paths (`fast_paths.zig`), and inline `MLOAD`/`MSTORE`/`CALLDATALOAD`/`DIV`/`MOD`/`CLZ`.
4. Native x86_64 System V ABI code generator (`x86_64_codegen.zig`, `x86_64_lower.zig`, `x86_64_emitter.zig`) alongside AArch64.

See [Benchmarks and native JIT](../src/pages/guides/benchmarks-and-jit.mdx) for measured M3 Max & Linux x86_64 timings (`#1` on `25 / 25` workloads vs `evm2-jit` and `revmc`).

---

## 2. Core JIT Upgrades

### 2.1 Wire `src/jit/` into `Evm` (`src/jit/evm_bridge.zig` + `src/evm.zig`)
- Comptime `enable_jit: bool = false`, `jit_hot_threshold: u32 = 2`, and `jit_cache_capacity: usize = 64` live on `EvmConfig`. When `enable_jit == false`, zero bytes and zero instructions are added to `Evm`.
- `jit_bridge: JitBridge(Self)` field on `Evm` when `enable_jit == true` (matching `bench/compare/runners/guillotine/main.zig`'s `@hasField(EvmType, "jit_bridge")` hook).
- `JitBridge` owns a fork-keyed `JitCache` (`capacity = config.jit_cache_capacity`, default `64`, backed by a refcounted 4 KiB-aligned 256 KiB `MAP_JIT` `ExecPool` in `src/jit/jit_mem.zig`) and constructs `JitContext` directly over the `Evm`'s pooled `FrameStackPool` buffer and `FrameMemoryPool` reservation (zero per-call heap allocation).
- On `ExitCode.fallback`, `Evm` seamlessly replays the frame on Tier 1 (`Frame`) with identical entry state (guaranteed by `RunGuard` for pure calls, and by disabling fallback once any host side-effect has executed).
- `bench/compare/runners/guillotine/main.zig` compiles `guillotine-jit` with `.enable_jit = true` and reports genuine native JIT compile + execution timings.

### 2.2 High-Speed AArch64 Codegen Upgrades (`src/jit/lower.zig`, `src/jit/codegen.zig`, `src/jit/analysis.zig`)

1. **Inline Constant-Operand & Branch Fusions (Huge Win on `fibonacci`, `factorial`, `snailtracer`, `burntpix`, `uniswap_v3_pool`):**
   - `PUSH imm + ADD/SUB/MUL/AND/OR/XOR`: emit direct immediate / 1-limb arithmetic without ever pushing the constant to `[R.sp]`!
   - `PUSH (2^160 - 1) + AND`: clear upper limbs (`x2 &= 0xFFFFFFFF`, `x3 = 0`) in 2 instructions.
   - `PUSH0/PUSH1 shift + SHL/SHR`: emit inline 4-limb shift (for 1-limb or general constant shifts) with zero C helper call!
   - `ISZERO + PUSH target + JUMPI` and `EQ/LT/GT/SLT/SGT + PUSH target + JUMPI`: emit native `cmp`/`sbcs` + direct `b.cond target` without materializing a boolean onto the stack and popping it!
   - `PUSH target + JUMP`: direct unconditional `b target`.
   - Constant folding of `PUSH a; PUSH b; ADD/SUB/MUL/SHL` directly at compile time.

2. **Intra-Block Register Stack Window + Static-Jump Carry + 64-Bit Narrow-Word Specialization (`src/jit/vstack.zig`):**
   - Maintain a compile-time **virtual stack** across straight-line fallthrough, static loop entries, and forward unconditional static `PUSH;JUMP` targets (`block.carry` in `analysis.zig`), carrying up to three stack items directly in registers without store/reload roundtrips. Other control transfers materialize stack values as needed:
     - Each virtual slot is one of:
       - `.const_u256(val)` — deferred constant (never written to memory unless spilled or consumed by a non-specialized op!)
       - `.reg_u64(reg)` — **known 64-bit narrow value** (upper 3 limbs are statically guaranteed zero!) held in a single ARM64 general-purpose register (`x0–x13` and callee-saved `x26–x28`)!
       - `.reg_u256(r0..r3)` or `.mem(sp_offset)` — full 256-bit value.
     - Sources of guaranteed `.reg_u64`: `PUSH0..PUSH8`, `CALLDATASIZE`, `CODESIZE`, `MSIZE`, `GAS`, `PC`, `RETURNDATASIZE`, `ISZERO`, `EQ`, `LT`, `GT`, `SLT`, `SGT`, `BYTE`, `CLZ`, `AND` with 64-bit mask, `SHR` by `>= 192`.
     - **64-bit fast-path lowering:**
       - `u64 + u64` → single `adds rd, ra, rb` + carry check (`b.cs` slow path / `cset` into limb 1) — 2 instructions instead of 12!
       - `u64 - u64` → single `subs` (borrow produces full 256-bit two's complement only on borrow!).
       - `u64 * u64` → `mul lo` + `umulh hi` (2 instructions instead of 28-instruction `mul256`!).
       - `u64 / u64`, `u64 % u64` → single hardware `udiv` / `msub` (zero C helper call!!).
       - `u64 < u64`, `u64 > u64`, `u64 == u64` → single `cmp` + `cset` (or fused directly into `b.cond` for `JUMPI`!).
       - `DUP1..DUP16` / `SWAP1..SWAP16` on virtual stack entries → **ZERO emitted instructions** (pure compile-time slot permutation!!).

3. **Inline Fast-Path Memory & Calldata Lowering:**
   - **`MLOAD` / `MSTORE` / `MSTORE8`:** Fused `LDP` ptr+len bounds checks in `fast_paths.zig` (`boundsCheckWithPtr`) test `off + 32 <= ctx.memory_len` and load/store directly with ARM64 `ldp`/`rev` or `rev`/`stp` (zero C helper call, zero gas recalculation; `known_mem_bound` and `seg_remaining_gas` coalesce across consecutive memory/gas ops). Only branch to the slow-path C helper when `off + 32 > memory_len` (memory expansion).
   - **`CALLDATALOAD`:** Fused `LDP` ptr+len bounds check `off + 32 <= ctx.calldata_len` → direct `ldp` + `rev` from `ctx.calldata_ptr + off`; slow path only for truncated tail/OOB.
   - **`DIV` / `MOD` / `SDIV` / `SMOD` / `SHL` / `SHR` / `SAR` / `BYTE` / `CLZ`:** Constant `DIV`/`MOD`/`SDIV`/`SMOD`/`SAR`/`SIGNEXTEND`/`EXP` folding & Hacker's Delight `signedMagic64` / power-of-2 shift lowering for const signed `SDIV`, plus dynamic `hi_limbs == 0` 64-bit hardware `udiv`/`sdiv` fast paths and inline `CLZ`.

### 2.3 Inline Environment Opcodes & Full Stateful Host Trampolines (`src/jit/host_trampolines.zig`)
All 10 environment opcodes (`ORIGIN`, `GASPRICE`, `COINBASE`, `TIMESTAMP`, `NUMBER`, `PREVRANDAO`, `GASLIMIT`, `CHAINID`, `BASEFEE`, `BLOBBASEFEE`) inline directly from `JitContext` on both AArch64 and x86_64 (64-bit scalars stay narrow in `.reg64`). `RuntimeHelpers` and `JitContext` additionally provide stateful host trampolines (when `ctx.host_ctx != null`), enabling **ALL mainnet DeFi contracts** (`erc20_transfer`, `uniswap_v3_pool`, `curve_stableswap`, `weth`, `seaport`, `fiat_token`, `usdc_proxy`, `loop_storage`, `loop_staticcall`) to JIT-compile and run natively!

Host trampolines (using C calling convention, updating `ctx.gas_remaining` and `ctx.stack_ptr`, returning `0` or `ExitCode`):
- **Environment/Context (cheap inline or tiny helper):** `ADDRESS`, `ORIGIN`, `CALLER`, `CALLVALUE`, `GASPRICE`, `COINBASE`, `TIMESTAMP`, `NUMBER`, `PREVRANDAO`, `GASLIMIT`, `CHAINID`, `BASEFEE`, `BLOBBASEFEE`, `SELFBALANCE`, `BALANCE`, `BLOCKHASH`, `BLOBHASH`, `CODESIZE`, `CODECOPY`, `CALLDATACOPY`, `EXTCODESIZE`, `EXTCODEHASH`, `EXTCODECOPY`, `RETURNDATASIZE`, `RETURNDATACOPY`.
- **Storage & Transient Storage:** `SLOAD`, `SSTORE`, `TLOAD`, `TSTORE` (calling straight into `Evm`'s fast `AccessList` + `SlotStore` + `Journal`!).
- **Logging:** `LOG0`–`LOG4` (respecting `is_static` write-protection check!).
- **Sub-calls & Creations:** `CALL`, `CALLCODE`, `DELEGATECALL`, `STATICCALL`, `CREATE`, `CREATE2`, `SELFDESTRUCT` (re-entering `Evm.inner_call`, which itself can invoke Tier 2 JIT for nested callees!).
- **Static-context enforcement:** `Options.is_static: bool` baked into compiled code (or checked via `ctx.is_static`), so `SSTORE`/`TSTORE`/`LOG*`/`CREATE*`/`SELFDESTRUCT`/value-`CALL` trap with `WriteProtection` identically to `Frame`.

### 2.4 Native x86_64 Backend (`src/jit/x86_64_codegen.zig`)
- Build `x86_64_codegen.zig` on top of the existing `src/jit/x86_64_emitter.zig` sharing the exact same `analysis.zig`, `Options`, `JitContext`, `RuntimeHelpers`, `JitCache`, and `JitMem` (`mmap` + `mprotect` W^X on Linux x86_64).
- Register map (System V AMD64 ABI): `rbx = ctx`, `r12 = sp`, `r13 = gas`, `r14 = helpers`, `r15 = budget`, `rbp = mem_ptr/frame`, `rax/rcx/rdx/rsi/rdi/r8–r11` scratch + virtual stack registers.
- Support the same pure + stateful opcodes and pass `zig build test-jit` on Linux x86_64 as well as macOS ARM64.

---

## 3. Correctness & Security Contract

1. **Zero-crash invariant:** Every JIT-compiled program validates stack underflow/overflow at basic-block entry, bounds-checks all dynamic jumps against the exact JUMPDEST bitmap/table, checks gas before every segment and dynamic op, enforces `memory_limit`, and decrements `instruction_budget`.
2. **Fork-accurate caching:** `JitCache` key includes `(code_hash, hardfork, is_static, enable_stateful)`.
3. **3-Way Differential Verification:** Every new JIT optimization and opcode MUST pass:
   - `zig build test-jit` (unit + AArch64 simulator + native + 3-way differential vs `Frame` and `MinimalEvm`),
   - All 25 `bench/compare/` workloads under the 0-tolerance gas + byte-for-byte output gate (`guillotine-jit`),
   - Official EEST state tests (`66,652 / 66,652`) with `enable_jit = true, jit_hot_threshold = 1`!
4. **Target Performance (Apple M3 Max, `guillotine-jit`):**
   - `snailtracer`: `31.5 ms → ≤ 18 ms` (compile `< 500 µs` vs `revmc` `6.57 s`)
   - `burntpix`: `26.8 ms → ≤ 10 ms` (compile `< 500 µs` vs `evm2-jit` `2.31 s`)
   - `fibonacci` / `factorial`: `12.6 µs → ≤ 2.5 µs` (compile `< 30 µs` vs `10–20 ms`)
   - `loop_memory`: `54.0 µs → ≤ 16 µs`
   - `loop_arithmetic`: `115 µs → ≤ 55 µs` (with 64-bit narrow-word fast paths!)
   - `uniswap_v3_pool` / `curve_stableswap` / `erc20_transfer`: native JIT execution beating interpreter speeds with sub-millisecond compile times!
