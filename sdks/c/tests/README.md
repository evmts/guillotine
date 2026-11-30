# C SDK tests

Run from the repository root:

```sh
make -f sdks/c/Makefile simple
make -f sdks/c/Makefile basic
make -f sdks/c/Makefile safety
make -f sdks/c/Makefile v2
make -f sdks/c/Makefile v4
make -f sdks/c/Makefile test    # simple, basic, v2, v4, and safety
```

The Makefile calls `zig`, which must be Zig 0.17.1. When another version is
first on `PATH`, pass the compiler: `make -f sdks/c/Makefile test ZIG=/path/to/zig`.

`simple_test.c` compiles the public header and checks inline array widths,
byte-sized enum representations, and 64-bit struct sizes and offsets. It does
not load the library or prove native execution.

`basic_test.c` links the shared library and exercises initialization, handle
creation and destruction, balances, contract execution, CREATE deployment
with deployed-code readback, trace JSON from tracing handles, and revert
output with a bounded error string.

`safety_test.c` is the conformance reference for language bindings. It checks
that NULL, foreign, destroyed, and cleaned-up handles are rejected without a
crash; invalid configuration bytes return NULL; double destroy is reported;
each handle has isolated state; ORIGIN matches the caller in both
`guillotine_call` and `guillotine_simulate`; test-mode and tracing handles
work through the unsuffixed functions; repeated large calls and invalid
bytecode do not grow resident memory; and chain ids 1, 8453, 84532,
11155111, and `UINT64_MAX` round-trip through CHAINID. It also checks that a
tracing handle reports exact steps for a contract that reads preset storage
and for a JUMPDEST + GAS loop (per-instruction gas, the value GAS pushes);
that a self-recursive contract ends cleanly on a 2 MiB thread for every
configuration, with nested frames in the trace; that the first handle of the
process can be created on a 512 KiB thread and the library runs on a 256 KiB
thread; that test-mode calls with gas 100 and 21000 return a result; that
handle tokens are monotonic and never reused; that
`evm_dispatch_pretty_print` survives undefined opcodes and jump targets wider
than 32 bits; that `evm_bytecode_analyze` zeroes its output before failing;
that `guillotine_get_code` returns the code stored under a delegated account;
and that the KZG point evaluation precompile verifies a proof.

`v4_test.c` covers the C ABI v4. Execution tiers: the defaults of
`guillotine_execution_options_default`, rejection of an unreadable struct and
of an unsupported `cold_tier0_osr_gas`, and all 8 combinations of fusion,
Tier 0 and JIT returning the output and `gas_left` of the default handle on
six calls of a loop contract that crosses the Tier 0 promotion threshold; JIT
handles must report native frames exactly from the hot threshold on; and a
self-recursive contract reaching the 1024 depth limit with the same `gas_left`
in every combination. Parallel
block execution: a 28-transaction block (nonce chains, a contended storage
slot, transfers, a log, a revert, a CREATE) must give identical
per-transaction results and post-state through serial
`guillotine_execute_tx`, `guillotine_execute_block_parallel` with 1 worker and
with 4 workers; an invalid block must name its transaction and leave the
state unchanged; and a JIT + Tier 0 handle must execute the block and continue
from its post-state.

`basic`, `safety`, `v2` and `v4` run `zig build shared` first. Native crypto
dependencies must be available for the selected target.

For other architectures, compare all struct sizes, alignment, and field
offsets against the Zig `extern struct` declarations, not only the 64-bit
sizes. See [Building custom SDKs](../../../docs/building-custom-sdks.md) for
the ABI and ownership rules.
