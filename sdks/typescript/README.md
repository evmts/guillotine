# @tevm/guillotine

TypeScript bindings for the [Guillotine](https://github.com/evmts/guillotine) EVM. The package runs natively in **Node.js ≥ 20** (via the zero-`node-gyp` Node-API addon `guillotine.node`) and **Bun ≥ 1.1** (via either `guillotine.node` or [Bun FFI](https://bun.sh/docs/api/ffi) over `libguillotine_ffi`); the C ABI is [`sdks/c/include/guillotine.h`](../c/include/guillotine.h).

| Runtime | Status | Transport |
| --- | --- | --- |
| Node.js ≥ 20 | Supported | Zero-`node-gyp` Node-API (`guillotine.node`) |
| Bun ≥ 1.1 | Supported | Node-API (`guillotine.node`) or Bun FFI (`libguillotine_ffi`) |
| Browsers | Not supported | Use `evmts/guillotine-mini` for WASM browser execution |

## Install

```bash
npm install @tevm/guillotine
# or
bun add @tevm/guillotine
```

Version `0.1.1` runs only in Bun, on macOS arm64 and Linux x64. It has no Node-API addon, so it fails
to load in Node.js, and it has no platform packages, chain selection, execution tier options, or
parallel blocks. If npm installs `0.1.1`, [build from a checkout](#develop) to use those.

In later versions, the matching optional platform package supplies the binaries: no Zig, Rust, or
node-gyp is needed. Prebuilds cover macOS arm64/x64 and Linux glibc arm64/x64.
Linux requires glibc >= 2.28 and the system libunwind runtime. Keep optional
dependencies enabled (npm install --include=optional).

Windows MSVC and Alpine/musl prebuilds are not published. The optional
dependencies and resolver include a Windows MSVC target, but the vendored
Windows crypto build currently forces the GNU Rust ABI.
Windows users can use WSL2.

The package resolves the native binary in order:

1. `GuillotineEvm.create(block, { libraryPath })`
2. `GUILLOTINE_NAPI_PATH` (for `guillotine.node`)
3. `GUILLOTINE_LIB_PATH` (for `libguillotine_ffi.<dylib|so|dll>` on Bun)
4. Installed `@tevm/guillotine-<platform>-<arch>[-gnu|-msvc]` optional package
5. Local `prebuilds/<platform>-<arch>/`
6. Repository `zig-out/lib/`

## Use

```ts
import { Address, Bytes, GuillotineEvm, U256 } from '@tevm/guillotine'

using evm = await GuillotineEvm.create({ number: 1n, baseFee: 10n, chainId: 1n })

const caller = Address.fromHex('0x00000000000000000000000000000000000000a1')
const contract = Address.fromHex('0x00000000000000000000000000000000000010c0')

// PUSH1 2 PUSH1 3 ADD PUSH1 0 MSTORE PUSH1 32 PUSH1 0 RETURN
await evm.setCode(contract, Bytes.fromHex('0x600260030160005260206000f3'))

const gas = 1_000_000n
const result = await evm.call({ caller, to: contract, value: U256.zero(), input: Bytes.empty(), gas })

result.success // true
U256.fromBytes(result.output.toBytes()).toBigInt() // 5n
result.getGasUsed(gas) // includes the 21000 intrinsic gas

// Update block context in place without losing the warm dispatch cache
await evm.setBlockInfo({ number: 2n, baseFee: 10n, chainId: 1n })

// Execute a full EIP-1559 transaction (intrinsic gas, nonce, EIP-7623 floor, EIP-7825 cap)
await evm.setBalance(caller, U256.fromBigInt(1_000_000_000n))
const tx = await evm.executeTx({
	from: caller,
	to: contract,
	gasLimit: 100_000n,
	maxFeePerGas: U256.fromBigInt(20n),
	maxPriorityFeePerGas: U256.fromBigInt(5n),
})
```

`using` releases the native handle at scope exit. Without it, call `evm.dispose()` (or `close()`); both are idempotent, and a `FinalizationRegistry` acts as a GC safety net.

## API

Every state, simulation, and transaction method works across mainnet, `tracing` (`structLogs`), `callTracer` (structured Geth call trees), and `hardfork` (`'shanghai' | 'cancun' | 'prague' | 'osaka'`) handles:

| Method / Option | Behavior |
| --- | --- |
| `GuillotineEvm.create(block, { tracing: true })` | Full per-opcode `structLogs` trace JSON |
| `GuillotineEvm.create(block, { callTracer: true })` | Compact nested call-tree JSON without per-opcode overhead |
| `GuillotineEvm.create(block, { hardfork: 'cancun' })` | Select Shanghai, Cancun, Prague, or Osaka semantics |
| `call(params)` | Execute message call or CREATE/CREATE2 and commit state |
| `simulate(params)` | Execute CALL without committing state |
| `GuillotineEvm.create(block, { enableJit: true, jitHotThreshold: 2 })` | Choose execution tiers (see below) |
| `executeTx(params)` | Full Ethereum transaction lifecycle (fees, nonce, refunds, floor, caps) |
| `executeBlockParallel(txs, { threads })` | Execute one block on Block-STM workers; results and post-state equal serial `executeTx` |
| `getExecutionOptions()`, `getJitStats()` | The tiers the EVM runs with, and its JIT counters (`null` without the JIT) |
| `GuillotineEvm.jitSupported()` | Whether the native library can run JIT code on this host |
| `setBlockInfo(block)` | Update block context in place without recreating the EVM |
| `setBalance`, `getBalance`, `setNonce`, `getNonce` | Account balance and nonce access |
| `setCode`, `getCode`, `setStorage`, `getStorage` | Bytecode and storage slot access |

### Chain selection

Use `listChains()` to see the registered chains and `getChainInfo()` to look one up by
name or bigint ID. The `chain` option selects the consensus rules. Setting
`block.chainId` alone only changes the block context. A chain selection cannot be
combined with `tracing`, `callTracer` or `hardfork`.

```ts
import { getChainInfo, GuillotineEvm } from '@tevm/guillotine'

const base = await getChainInfo('base')
using evm = await GuillotineEvm.create({}, { chain: base.chainId })
console.log(await evm.getChainId()) // 8453n
```

Pass a `ChainTxMeta` object as the second argument to `evm.executeChainTx(tx, meta)`.
For a regular Base transaction, set `meta.txEnvelope` to the signed transaction
bytes (`Uint8Array`) matching `tx`. Omitting the envelope raises `MissingTxEnvelope`.
To supply L1 fee parameters explicitly, set `hasL1Context: true` as in the
[Base transaction test](https://github.com/evmts/guillotine/blob/main/sdks/typescript/src/chains.test.ts).

### Execution tiers

Tiers change how fast code runs, never what it computes. Every combination returns the same results, gas and state.

| Option | Default | Tier |
| --- | --- | --- |
| `enableColdTier0` | `true` | Tier 0: baseline interpreter for code that misses the dispatch cache |
| `coldTier0OsrGas` | `50000n` | Kept for compatibility and no longer read: per-block visit counts decide when code moves to Tier 1. With Tier 0 on, any other value is rejected |
| `enableFusion` | `true` | Tier 1: fuse common opcode sequences into one dispatch step |
| `enableJit` | `false` | Tier 2: native code for hot contracts (AArch64 and x86_64) |
| `jitHotThreshold` | `2` | Calls of one code hash before it compiles |

```ts
using evm = await GuillotineEvm.create({}, { enableJit: true, jitHotThreshold: 2 })
const stats = await evm.getJitStats() // { nativeFrames, interpretedFrames, unhashedFrames, compileFailures }
```

Tier options select an Osaka EVM and cannot be combined with `tracing`, `callTracer` or `hardfork`.

### Parallel block execution

`executeBlockParallel` runs the transactions of one block on Block-STM worker threads and commits the post-state. The result is deterministic: for every `threads` value (1 to 256, default 4) the per-transaction results and the post-state equal calling `executeTx` for each transaction in order.

```ts
const block = await evm.executeBlockParallel(
	[
		{ from: alice, to: bob, nonce: 0n, gasLimit: 21_000n, value: U256.fromBigInt(1n), maxFeePerGas: fee },
		{ from: carol, to: contract, nonce: 0n, gasLimit: 100_000n, maxFeePerGas: fee },
	],
	{ threads: 4 },
)
for (const tx of block.results) console.log(tx.success, tx.gasUsed, tx.output.toHex(), tx.logs)
```

It needs an Osaka EVM (the default) and transactions of type 0, 1 or 2. A transaction that fails admission (nonce, balance, intrinsic gas, EIP-7825 gas cap, fee caps) makes the block invalid: the call throws `ExecutionFailed` naming the transaction index, and the state is unchanged.

## Develop

From the repository root, build both native libraries, then test in both Bun and Node.js:

```bash
zig build shared napi -Doptimize=ReleaseFast -Dstrip=true
cd sdks/typescript
bun install
bun run build          # dist/ via tsup
bun run typecheck
bun test               # Bun FFI test suite, including the examples on this page
npm run test:node      # Node.js native Node-API E2E test suite
bun run test:napi      # the Node-API addon under Bun: tiers and parallel blocks
bun run lint:package   # publint --strict + attw
```

`bun run build:native` builds both `libguillotine_ffi` and `guillotine.node` in ReleaseFast and copies them into `prebuilds/<platform>-<arch>/` and the matching `npm/<target>/` package.

## License

MIT
