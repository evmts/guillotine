# Guillotine C FFI & EVMC v12

The native C ABI (v1–v4) is implemented in `src/evm_c_api.zig` and `src/evm_c_api_block.zig`, and declared in
[`include/guillotine.h`](include/guillotine.h). The standard EVMC ABI v12 shared
library (`evmc_create_guillotine`) is implemented in `src/evmc_c_api.zig` and
declared in [`include/evmc_guillotine.h`](include/evmc_guillotine.h).

Every language binding, including the universal Node.js + Bun `@tevm/guillotine`
package (`guillotine.node` via Node-API and `libguillotine_ffi` via Bun FFI),
uses `guillotine.h`. Pin the header and library to the same revision.

Run commands from the repository root with Zig `0.17.1` (pinned in `build.zig.zon`):

```sh
zig build shared -Doptimize=ReleaseFast -Dstrip=true
zig build evmc   -Doptimize=ReleaseFast -Dstrip=true
zig build napi   -Doptimize=ReleaseFast -Dstrip=true
zig build test-evmc
make -f sdks/c/Makefile test
```

| Make target | Program | Needs the native library |
| --- | --- | --- |
| `simple` | `tests/simple_test.c`: header compiles; 64-bit struct sizes and offsets | No |
| `basic` | `tests/basic_test.c`: state, execution, CREATE, tracing, revert | Yes |
| `safety` | `tests/safety_test.c`: handle validation, isolation, ORIGIN parity, memory growth, chain ids, cleanup | Yes |
| `v2` | `tests/v2_test.c`: `set_block_info`, `create_with_fork`, `call_tracer`, `GuillotineHostVTable`, `execute_tx`, `get_nonce` | Yes |
| `v4` | `tests/v4_test.c`: execution tiers (`create_with_options`, JIT stats), `execute_block_parallel` against serial `execute_tx` | Yes |
| `test` | `simple`, `basic`, `v2`, `v4`, and `safety` | Yes |
| `libs` | builds `shared`, `static`, `evmc` and `napi` | Builds it |
| `test-abi` | `zig build test-unit test-evmc`: Zig tests of the ABI sources | Builds it |

When another Zig version is first on `PATH`, pass the 0.17.1 compiler:
`make -f sdks/c/Makefile test ZIG=/path/to/zig`.

## Execution tiers and parallel blocks (C ABI v4)

```c
GuillotineExecutionOptions options;
guillotine_execution_options_default(&options); /* Tier 0 + fusion, no JIT */
options.enable_jit = true;                      /* Tier 2 on AArch64 and x86_64 */
options.jit_hot_threshold = 2;
EvmHandle *evm = guillotine_evm_create_with_options(&block, &options);

GuillotineBlockTx txs[2] = {0}; /* fill txs[i].params like TxParamsFFI */
GuillotineBlockResult *result = guillotine_execute_block_parallel(evm, txs, 2, 4);
if (result == NULL) puts(guillotine_get_last_error()); /* names the transaction */
guillotine_free_block_result(result);
```

Tiers never change results. `guillotine_execute_block_parallel` returns, for
every thread count, the per-transaction results and post-state of running the
block through `guillotine_execute_tx` in order.

EVMC builds one EVM per message, so every message starts cold: it runs in Tier 0
and a hot loop promotes its frame to Tier 1. `set_option("fusion", "0" | "1")`
switches Tier 1 fusion. Tier 0 is always on and the JIT always off, and
`set_option` reports that: `("cold_tier0", "1")` and `("jit", "0")` succeed,
`("cold_tier0", "0")` and `("jit", "1")` return `EVMC_SET_OPTION_INVALID_VALUE`.

The shared libraries are `zig-out/lib/libguillotine_ffi.{dylib,so}`,
`zig-out/lib/libguillotine_evmc.{dylib,so}`, and `zig-out/lib/guillotine.node`.

Compile with `-Isdks/c/include` and link with `-Lzig-out/lib -lguillotine_ffi`.
Read [Building custom SDKs](../../docs/building-custom-sdks.md) for the exported
function inventory, struct layouts, ownership, errors, threading, and templates
for Python, Go, Rust, Swift, Kotlin/JNI, Node.js, and Bun.
