<p align="center">
  <img height="220" alt="Guillotine" src="https://github.com/user-attachments/assets/1effa677-d931-4453-8e98-2a70372efd91" />
</p>

# Guillotine

An Ethereum Virtual Machine written in Zig, built around a register-passing tailcall dispatch engine.

**Apple silicon** · [Run transaction batches with Metal](tools/gpu-evm/README.md) · [Configure zEVM GPU comparisons](tools/gpu-evm/ZEVM.md) · [Benchmark synthetic MEV search](tools/gpu-evm/MEV.md). The experimental GPU engine is opt-in. The standard EVM runs on the CPU.

**Status**: `v0.1.1` (Beta). Passes 100% of official Ethereum Execution Spec Tests (`66,652 / 66,652`, Frontier through Osaka, fusions on and off), `116,384 / 116,384` Zig↔Lean 4 differential fuzz vectors, `219` `#audit_proof`-audited Zean direct Zig `0.17.1` AIR → Lean `4.35.0` theorems (`55` in [`GuillotineZean`](verify/lean/GuillotineZean.lean) + `164` in [`GuillotineEthLib`](verify/lean/GuillotineEthLib/MainTheorem.lean) against canonical `ethereum/EthLib`), `315` public (`365` total) hand-authored Lean 4 theorems across `20` [`GuillotineVerify`](verify/lean/GuillotineVerify/) modules (0 `sorry`, 0 `bv_decide`, 0 warnings across 23 linters via [`GuillotineLint`](verify/lean/GuillotineLint/AxiomCheck.lean)), `176 / 176` SMT proofs (`286` source pins), `44 / 44` LLVM 20 IR proofs, and `724 / 724` CI-enforced memory safety scopes ([`MEMORY.md`](MEMORY.md)).

## How does it work?

Instead of a bytecode `while` + `switch` loop, Guillotine analyzes contract bytecode into a flat schedule of 8-byte untagged dispatch items (`Dispatch.Item`). Basic blocks batch static gas and stack bounds checks up front, jump targets resolve through an O(1) dense bitmap table, and common opcode sequences (`PUSH+ADD`, `ISZERO+PUSH+JUMPI`, `DUP+MSTORE`, inline multi-limb `PUSH9`–`PUSH32`) fuse into single handlers.

Each opcode handler is a `preserve_none` tailcall (`@call(.always_tail, ...)`, native in stock Zig `0.17.1`) that keeps hot interpreter state — frame pointer, schedule cursor, stack pointer, remaining gas, and top-of-stack limbs `t0..t3` — live in registers with zero prologue/epilogue spills. Execution state uses O(1) undo-log database snapshots and pooled per-depth stack and memory buffers so nested calls avoid allocation churn.

### Features

- **Full mainnet hardfork & post-quantum coverage**: All 21 `Hardfork` variants from Frontier through Prague/Pectra and Osaka/Fusaka (default: EIP-7702, EIP-7623, EIP-4844, EIP-2537 BLS12-381, EIP-2935, EIP-7951 P256VERIFY, EIP-7610, EIP-7939 CLZ, EIP-7823/7825/7883), Amsterdam/Glamsterdam (`EIP-7928`, `EIP-8037`), and **Bogotá/Hegotá post-quantum readiness** (`EIP-8141` Frame Transactions `0x06`, `EIP-8250` keyed nonces, `EIP-8288` `ProofVerifier` hook, opt-in PQ precompiles `0x0200`–`0x0204` for FIPS-204 `ML-DSA`, negacyclic `NTT`, and 128-bit Keccak-256 `LeanSphincs` V2; see [Post-Quantum & Hegotá Guide](docs/src/pages/guides/post-quantum.mdx)).
- **Multi-chain EVM framework & Layer 2 execution**:
  - **Multi-chain (`src/chains/`, `chains` module)**: Comptime `ChainSpec`, `ChainId` registry, 7 `EvmProfiles` (`portable`, `optimized`, `keccak_cached`, `jit_balanced`, `jit_aggressive`, `tier1_only`, `no_fusion`), `EvmConfig.disabled_precompiles`, 256 KiB bytecode-size ceiling, and reusable `ChainHost`. Implements Ethereum, Base, OP Mainnet, Arbitrum One and Nova, Polygon PoS, BNB Smart Chain, Avalanche, HyperEVM, Monad, Robinhood Chain, Ink, Arc, Plasma, Mantle, X Layer, Tempo, Flare, Gnosis, Cronos and World Chain ([names and chain IDs](docs/src/pages/guides/multi-chain.mdx#registered-chains)). **Polygon PoS** (`137` mainnet / `80002` Amoy, pinned to `0xPolygon/bor`, 18 Bor hardforks London–Salvador, `BurntContract` transitions, Ahmedabad 32 KiB limit, PIP-58/75/79, Bor StateSync) is the reference pattern for new chains ([docs/dev/CHAINS-PATTERN.md](docs/dev/CHAINS-PATTERN.md)).
  - **Layer 2 (`src/layer2/`, `layer2` module)**: **Base** mainnet tip (Bedrock through Azul/Beryl/Cobalt/Denim — stateful native precompiles `ActivationRegistry`, `PolicyRegistry` V1–V3, `B20Factory`/`B20Token`, `TxContext`, `NonceManager`, and 200 ms `BaseTime`), **OP Stack** (Bedrock through Jovian), and experimental **Arbitrum Nitro** (One, Sepolia, Nova).
- **Three-tier adaptive execution, online Ski-Rental JIT & deterministic Block-STM**: Tier 0 zero-allocation `preserve_none` TCO cold baseline (`src/frame/tco_tier0.zig`, `baseline_interpreter.zig`), Tier 1 block-by-block fused dispatch (`src/frame/block_schedule.zig`, `src/preprocessor/dispatch.zig`), Tier 2 zero-LLVM native AArch64 + x86_64 JIT (`src/jit/`) with online Ski-Rental admission (`.ski_rental_ticks`, `.self_gas`, `.call_count`), separated decaying hotness directory, optional async background workers (`bg_workers`), Linux dual RW/RX `memfd` `ExecPool`, and mainnet JIT heuristic auditor (`zig build bench-jit-audit`), plus opt-in deterministic **Block-STM** parallel block execution (`src/block/`). See [`docs/performance/THREE-TIER-EXECUTION.md`](docs/performance/THREE-TIER-EXECUTION.md).
- **Fast native crypto & precompiles**: Pure-Zig GLV + 5×62-bit Safegcd secp256k1 `ECRECOVER`, hardware-accelerated `SHA256`, CIOS-squaring `MODEXP`, Barrett `MULMOD` (`src/core/barrett_mulmod.zig`), pure-Zig BN254 multi-Miller loop with ARM64 NEON, all 7 EIP-2537 BLS12-381 ops directly on `blst`, custom `blst` KZG 4844 point-evaluation verifier with lazy setup init, pluggable `aws-lc-rs` `P256VERIFY` (`0x100`) with pure-Zig fallback, Round-0 / ARMv8.2 SHA3 Keccak, opt-in `KeccakCache` (`EvmConfig.enable_keccak_cache`), and SIMD calldata token counting.
- **Dual Lean `4.35.0` formal verification (Zean + EthLib + Lean 4) + SMT + LLVM 20 IR**: Direct Zig `0.17.1` AIR → Lean 4 proofs via **Zean** ([`GuillotineZean`](verify/lean/GuillotineZean.lean) — 24 kernels / `55` `#audit_proof` theorems, e.g. [`bsearch_jump_table_u32_safe`](verify/lean/GuillotineZean/JumpBsearch/Proofs.lean#L396-L408), plus [`GuillotineEthLib`](verify/lean/GuillotineEthLib/MainTheorem.lean) — `164` `#audit_proof` refinement theorems directly against canonical `ethereum/EthLib` Fusaka including [`frame_mainnet_refines_ethlib_runFrame`](verify/lean/GuillotineEthLib/MainTheorem.lean#L139-L157), recursive [`processMessage_mainnet_refines_ethlib`](verify/lean/GuillotineEthLib/MainTheorem.lean#L287), and concrete witness [`concrete_mixed_host_and_zig_witness`](verify/lean/GuillotineEthLib/MainTheorem.lean#L374-L387)), hand-authored Lean 4 models & executable spec ([`GuillotineVerify`](verify/lean/GuillotineVerify/) — `20` modules / `315` public theorems, e.g. [`execSynthetic_eq_execFullSeq`](verify/lean/GuillotineVerify/FusionsComplete.lean#L1152-L1168), [`barrett_mulmod_correct`](verify/lean/GuillotineVerify/PerfOptimizations.lean#L259-L289), [`handleBox_temporal_and_aba_safe`](verify/lean/GuillotineVerify/MemoryAudit.lean#L271-L284), [`block_stm_serializable`](verify/lean/GuillotineVerify/BlockSTM.lean#L193-L198); [`GuillotineSpec`](verify/lean/GuillotineSpec/) — `9` modules), repository-wide pure-kernel axiom & 23-linter gate ([`GuillotineLint/AxiomCheck.lean`](verify/lean/GuillotineLint/AxiomCheck.lean), [Trail of Bits `writing-lean-proofs`](.agents/skills/writing-lean-proofs/SKILL.md)), `116,384`-vector Zig↔Lean differential fuzzer, `176` fail-closed SMT theorems across `286` source pins (`verify/smt/`), and `44` `ReleaseFast` LLVM 20 IR equivalence & poison/UB proofs (`verify/llvm/`).
- **Four supported integration surfaces**: Native Zig package (6 public modules: `evm`, `voltaire`, `crypto`, `precompiles`, `layer2`, `chains`), C ABI v4 (`66` exported symbols in `libguillotine_ffi` + `sdks/c/include/guillotine.h`), EVMC v12 (`zig build evmc`), and TypeScript SDK (`@tevm/guillotine`, Node.js ≥ 20 Node-API + Bun ≥ 1.1 FFI, `353` Bun tests + Node.js E2E + N-API parity).

## Benchmarks

Explore interactive live charts and full cross-EVM results at **[benchmarks.tevm.sh](https://benchmarks.tevm.sh)**, and see [evm2 stable and nightly on Linux](https://guillotine.tevm.sh/guides/evm2-stable-nightly) for paired warm and cold results across the microbenchmarks and 100-block replay.

## Verification & Testing

| Layer | Result | Command |
| --- | --- | --- |
| Fast static hygiene gate (`ast-check`, `fmt`, TigerStyle, C ABI, Lean, SMT pins) | 100% passing (`<5 s`, `66` FFI + `2` EVMC symbols, `75` Lean files) | `zig build check` |
| Official EEST state tests (`tests@v21.0.3`, fusions ON & OFF) | `66,652 / 66,652` (`100.00%`, `ReleaseSafe` & `ReleaseFast`) | `zig build state-tests -Doptimize=ReleaseSafe` |
| Zean direct Zig `0.17.1` AIR → Lean `4.35.0` proofs | `55` [`GuillotineZean`](verify/lean/GuillotineZean.lean) + `164` [`GuillotineEthLib`](verify/lean/GuillotineEthLib/MainTheorem.lean) `#audit_proof` theorems (`0` `sorry`) | `zig build verify-zean` (`verify-ethlib`) |
| Hand-authored Lean `4.35.0` proofs, lint gates & differential fuzzer | `20` [`GuillotineVerify`](verify/lean/GuillotineVerify/) modules (`315` public / `365` total theorems), [`GuillotineLint`](verify/lean/GuillotineLint/AxiomCheck.lean) (`0` warnings / 23 linters) + `116,384 / 116,384` (`0` mismatches) | `zig build verify-lean-lint && FUZZ_ITERS=2000 zig build test-lean-diff -Doptimize=ReleaseSafe` |
| SMT bitvector proofs (Bitwuzla + Z3) | `176 / 176` theorems (+ opcode-table audit, `286` source pins) | `zig build verify-smt` |
| Full formal verification suite (LLVM 20 IR + SMT + Lean + Zean/EthLib) | `44 / 44` IR pairs, `176` SMT, `20` Lean, `17` Zean, `24` EthLib & `2` Lint modules | `zig build verify` (`verify-ir`, `verify-smt`, `verify-lean`, `verify-zean`) |
| Core Zig & multi-chain suites (unit, opcodes, fusions, precompiles, L2, chains, fuzz, JIT) | 100% passing (incl. `23` Zig fuzz modules / `144` fuzz test blocks, AArch64+x86_64 JIT, Base Denim, Polygon PoS) | `zig build test && zig build test-chains` |
| Multi-threaded havoc fuzz campaign | `120` targets, `0` open crashes (`.fuzz-crashes/`) | `zig build fuzz-campaign -Doptimize=ReleaseSafe -- --seconds=60 --threads=8` |
| Memory safety audit linter (`MEMORY.md`) | `724 / 724` Zig scopes (`1,956` ops across `266` scanned files) + `30 / 30` Rust FFI exports (`0` drift) | `zig build check-memory-audit` |
| C SDK, EVMC v12 & Rust workspace E2E | 100% passing | `make -f sdks/c/Makefile -o build-core test && zig build test-evmc && cargo test --locked` |
| TypeScript SDK (`@tevm/guillotine`, Node-API & Bun FFI) | `353` Bun tests + Node.js E2E + N-API parity | `cd sdks/typescript && bun test && npm run test:node && bun run test:napi && bun run test:fuzz` |

16,907 Amsterdam EEST cases are skipped because Amsterdam is not yet finalized/implemented. Fetch the pinned fixtures first with `./scripts/fetch-eest-fixtures.sh`. Full methodology and CI coverage are documented in [Testing and verification](docs/src/pages/guides/testing-and-verification.mdx) and [Benchmarks and native JIT](docs/src/pages/guides/benchmarks-and-jit.mdx).

## Memory Safety

Every single allocation, reallocation, container growth, OS virtual-memory mapping (`mmap`/`VirtualAlloc`), thread spawn, FFI heap transfer, and free/deinit/unmap across Guillotine's production Zig codebase (`266` files scanned, `128` files with memory ops, `724` scopes, `1,956` operations) and Rust FFI crates (`30` `extern "C" fn` exports) is audited in **[`MEMORY.md`](MEMORY.md)** and published at **[guillotine.tevm.sh/guides/memory-safety](https://guillotine.tevm.sh/guides/memory-safety)**.

- **4-tier proof hierarchy**: **`[FV]`** Lean `4.35.0` ([`MemoryAudit.lean`](verify/lean/GuillotineVerify/MemoryAudit.lean#L271-L323), [`MemorySafety.lean`](verify/lean/GuillotineVerify/MemorySafety.lean#L236-L354), [`Memory.lean`](verify/lean/GuillotineVerify/Memory.lean), [`JitRuntime.lean`](verify/lean/GuillotineVerify/JitRuntime.lean), [`BlockSTM.lean`](verify/lean/GuillotineVerify/BlockSTM.lean#L193-L198), [`GuillotineZean/MemoryCopy/Proofs.lean`](verify/lean/GuillotineZean/MemoryCopy/Proofs.lean#L478-L488), `549 / 724` scopes) + Bitwuzla/Z3 SMT-LIB2 (`176` source-pinned theorems) → **`[FUZZ]`** leak-checked `std.testing.allocator` & `FailingAllocator` OOM fuzzing (`test/fuzz/memory_oom_audit_fuzz.zig` + `22` fuzz suites, `697 / 724` scopes) → **`[TEST]`** deterministic unit/integration/EEST suites (`724 / 724`) → **`[ARG]`** mandatory structured English safety argument (`724 / 724` scopes + `30 / 30` Rust FFI exports).
- **Zero-allocation-without-audit CI linter**: [`scripts/check-memory-audit.py`](scripts/check-memory-audit.py) (`zig build check-memory-audit`) runs in CI on every push and PR, failing immediately if any new allocation or free is added anywhere in production code without an exact entry, proof links, and safety argument in [`MEMORY.md`](MEMORY.md).

## Usage

### Zig

Add Guillotine to your `build.zig.zon`:

```console
$ zig fetch --save=guillotine https://github.com/evmts/guillotine/archive/refs/tags/v0.1.1.tar.gz
```

Wire the modules you need in your `build.zig` (`evm`, `voltaire`, `crypto`, `precompiles`, `layer2`, `chains`):

```zig
const guillotine = b.dependency("guillotine", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("evm", guillotine.module("evm"));
exe.root_module.addImport("voltaire", guillotine.module("voltaire"));
// Optional: exe.root_module.addImport("layer2", guillotine.module("layer2"));
// Optional: exe.root_module.addImport("chains", guillotine.module("chains"));
```

Execute bytecode:

```zig
const std = @import("std");
const evm = @import("evm");
const voltaire = @import("voltaire");

pub fn main() !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var db = evm.Database.init(allocator);
    defer db.deinit();

    var vm = try evm.MainnetEvm.init(
        allocator,
        &db,
        .{
            .chain_id = 1,
            .number = 1,
            .timestamp = 1700000000,
            .difficulty = 0,
            .gas_limit = 30_000_000,
            .coinbase = voltaire.ZERO_ADDRESS,
            .base_fee = 0,
            .prev_randao = @splat(0),
        },
        .{ .gas_limit = 1_000_000, .coinbase = voltaire.ZERO_ADDRESS, .chain_id = 1 },
        0,
        voltaire.ZERO_ADDRESS,
    );
    defer vm.deinit();

    const target = voltaire.Address.fromU256(0xc0);
    // PUSH1 2, PUSH1 3, ADD, PUSH1 0, MSTORE, PUSH1 32, PUSH1 0, RETURN
    const code = [_]u8{ 0x60, 0x02, 0x60, 0x03, 0x01, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };
    const code_hash = try db.set_code(&code);
    var acct = evm.Account.zero();
    acct.code_hash = code_hash;
    try db.set_account(target.bytes, acct);

    var res = vm.call(.{ .call = .{
        .caller = voltaire.Address.fromU256(0xa1),
        .to = target,
        .value = 0,
        .input = &.{},
        .gas = 100_000,
    } });
    defer res.deinit(allocator);
}
```

### TypeScript (Node.js & Bun)

```ts
import { Address, Bytes, GuillotineEvm, U256 } from '@tevm/guillotine'

using evm = await GuillotineEvm.create()

const alice = Address.fromHex('0x00000000000000000000000000000000000000a1')
const contract = Address.fromHex('0x00000000000000000000000000000000000000c0')

// PUSH1 2, PUSH1 3, ADD, PUSH1 0, MSTORE, PUSH1 32, PUSH1 0, RETURN
await evm.setCode(contract, Bytes.fromHex('0x600260030160005260206000f3'))

const result = await evm.call({
  caller: alice,
  to: contract,
  value: U256.zero(),
  input: Bytes.empty(),
  gas: 100_000n,
})

console.log(result.success, U256.fromBytes(result.output.toBytes()).toBigInt()) // true 5n
```

### C FFI

Build the shared library with `zig build shared -Doptimize=ReleaseFast -Dstrip=true` (or grab a prebuilt binary from [Releases](https://github.com/evmts/guillotine/releases)), include [`sdks/c/include/guillotine.h`](sdks/c/include/guillotine.h), and link `-lguillotine_ffi`:

```c
#include <string.h>
#include "guillotine.h"

int main(void) {
    guillotine_init();

    BlockInfoFFI block = {
        .number = 1, .timestamp = 1700000000,
        .gas_limit = 30000000, .chain_id = 1, .base_fee = 1,
    };
    EvmHandle *evm = guillotine_evm_create(&block);

    uint8_t addr[20] = {0};
    addr[19] = 0xc0;
    uint8_t code[] = {0x60, 0x02, 0x60, 0x03, 0x01, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3};
    guillotine_set_code(evm, addr, code, sizeof(code));

    CallParams params = {0};
    memcpy(params.to, addr, 20);
    params.gas = 100000;
    params.call_type = GUILLOTINE_CALL;

    EvmResult *res = guillotine_call(evm, &params);
    guillotine_free_result(res);
    guillotine_evm_destroy(evm);
    guillotine_cleanup();
    return 0;
}
```

### Other languages

Rather than maintaining stale wrapper packages for every language, Guillotine ships a stable C ABI plus a guide and agent skill for generating native bindings (Python, Go, Rust, Swift, Kotlin):

- Guide: [docs/building-custom-sdks.md](docs/building-custom-sdks.md)
- Agent skill: [.agents/skills/guillotine-sdk-builder/SKILL.md](.agents/skills/guillotine-sdk-builder/SKILL.md)
- Rust REVM-compatible adapter (backed by vendored [`guillotine-mini`](https://github.com/evmts/guillotine-mini)): [`evmts/guillotine-rs`](https://github.com/evmts/guillotine-rs)

## Compiling / Developing

Prerequisites:

- **Zig `0.17.1`** (stock toolchain; `preserve_none` tailcalls are built in, no compiler fork needed)
- **Rust stable** (builds the BN254/BLS12-381 static crypto wrappers automatically via `build.zig`)
- **Bun** (optional, for `sdks/typescript`)
- **Lean `4.35.0`**, **Zean** (`okcontract/zean`), and **Bitwuzla / Z3** (optional, for `verify-zean`, `verify-lean`, `verify-ir`, and `verify-smt`)

Common commands (run from repository root):

```console
$ zig build                       # build libraries and tools
$ zig build check                 # <5s static hygiene: ast-check, fmt, TigerStyle, C ABI, Lean, SMT pins
$ zig build check-memory-audit    # enforce MEMORY.md coverage across all production allocs/frees
$ zig build test                  # unit, opcode, integration, L2, precompile, fusion, modexp, fuzz, jit
$ zig build test-chains           # multi-chain unit + real-EVM host tests (e.g. Polygon PoS)
$ zig build test-evmc             # EVMC ABI v12 integration tests
$ zig build shared -Doptimize=ReleaseFast -Dstrip=true
$ zig build state-tests -Doptimize=ReleaseSafe
$ zig build bench                 # in-repo ReleaseFast suite
$ zig build bench-micro           # component microbenchmarks
$ zig build bench-chains          # multi-chain 7-profile sweeps
$ zig build fuzz-campaign -Doptimize=ReleaseSafe -- --seconds=30
```

Incremental subsystem builds, caching, and CI workflows are orchestrated with [Smithers](https://smithers.sh) (`.smithers/PACKAGE.ts`, `scripts/smthrs targets`), which is maintainer engineering/CI tooling and is never required to embed or run Guillotine.

## Tevm Ecosystem

Guillotine is the high-performance Zig execution engine in the **Tevm** Ethereum stack:

| Layer | Project | Role |
| --- | --- | --- |
| **Primitives & Crypto** | [Voltaire](https://voltaire.tevm.sh) (`evmts/voltaire`) | Ethereum primitives (`Address`, `Hash`, `U256`, RLP, ABI, SSZ) and native cryptography in Zig, TypeScript, and C ABI |
| **EVM Engines** | **Guillotine** ([guillotine.tevm.sh](https://guillotine.tevm.sh), `evmts/guillotine`) | High-performance Zig `0.17.1` EVM (3-tier adaptive execution, native JIT, Block-STM, L2/multi-chain, C/EVMC/Node-API/Bun) |
| | [guillotine-mini](https://mini.tevm.sh) (`evmts/guillotine-mini`) | Minimal, spec-first Zig reference EVM (Frontier–Osaka + Bogotá EIP-8141, compact WASM ABI, Lean 4 oracle) |
| **Nodes & Plugins** | [ZEVM](https://zevm.sh) (`evmts/zevm`) | Embeddable Zig Ethereum execution and light-client node (`Voltaire` + `Guillotine`, `flat_lsm`, JSON-RPC, Engine API, shadow-diff, MCP) |
| | [`ape-zevm`](https://github.com/evmts/ape-zevm) (`evmts/ape-zevm`) | ApeWorX Python plugin for ZEVM |
| | [Tevm](https://tevm.sh) (`evmts/tevm`) | TypeScript Ethereum node and developer toolkit for Browser, Bun, Deno, and Node.js |
| | [`tevm-effect`](https://github.com/evmts/tevm-effect) (`evmts/tevm-effect`) | Effect-native Tevm interface over ZEVM and Voltaire |
| **Apps & Frameworks** | [Stax](https://stack.tevm.sh) (`evmts/stax`) | Local-first, agentic full-stack Ethereum framework, Simulator Studio, and trustless wallet browser |
| | [Tevm Games](https://games.tevm.sh) (`evmts/tevm-games`) | Local-first browser arcade with Zig/WASM games and verifiable state channels on Base |
| **Benchmarks** | [`benchmark-methodology`](https://github.com/evmts/benchmark-methodology) · [`evm-client-benchmarks`](https://github.com/evmts/evm-client-benchmarks) | Cross-client Ethereum execution benchmarks ([benchmarks.tevm.sh](https://benchmarks.tevm.sh)) |

## Documentation

- Public docs site: [guillotine.tevm.sh](https://guillotine.tevm.sh) · [The Tevm stack](docs/src/pages/stack.mdx)
- Docs index: [docs/README.md](docs/README.md)
- Memory safety audit & proof registry: [MEMORY.md](MEMORY.md) · [guillotine.tevm.sh/guides/memory-safety](https://guillotine.tevm.sh/guides/memory-safety)
- Multi-chain pattern & top-20 spec matrix: [docs/dev/CHAINS-PATTERN.md](docs/dev/CHAINS-PATTERN.md)
- Live benchmarks & methodology: [benchmarks.tevm.sh](https://benchmarks.tevm.sh) · [bench/site/METHODOLOGY.md](bench/site/METHODOLOGY.md)
- Architecture & internals: [docs/dev/ARCHITECTURE.md](docs/dev/ARCHITECTURE.md)
- Changelog: [CHANGELOG.md](CHANGELOG.md)
- Contributor rules & engineering standards: [AGENTS.md](AGENTS.md) · [CONTRIBUTING.md](CONTRIBUTING.md)

## License

[MIT](LICENSE)
