# CLAUDE.md: @tevm/guillotine TypeScript SDK

## Architecture

`src/native/library.ts` loads either the Node-API addon (`guillotine.node`) or the Bun FFI library (`libguillotine_ffi`). `src/evm/evm.ts` wraps the handle API in `GuillotineEvm`. The ABI contract is `sdks/c/include/guillotine.h`; ownership, threading, and handle rules are in `docs/building-custom-sdks.md`. Read that before changing the binding.

Rules the binding depends on:

- Struct offsets in `evm.ts` are the LP64 layouts checked by `sdks/c/tests/simple_test.c`. Change both together.
- Copy every native buffer (`copyNative`) before `guillotine_free_result` / `guillotine_free_code`. Never keep a view of native memory.
- Zero-length inputs pass a 1-byte sentinel; Zig pointer parameters are non-optional.
- Use the backend operations for each handle type. Tracing handles support state reads and writes, calls and simulation.
- Validate u64 fields before native calls. Accept `chainId` as a u64 bigint or a non-negative safe integer number.
- Read `guillotine_get_last_error()` only right after a reported failure.
- Release handles explicitly with `dispose`, `close` or `using`. Unregister them from the `FinalizationRegistry` on release so only abandoned handles need finalization.

## Commands

```bash
zig build shared            # from the repository root
bun install
bun run build && bun run typecheck && bun test && bun run lint:package
```

`test/setup.ts` (bunfig preload) points `GUILLOTINE_LIB_PATH` at `../../zig-out/lib` when unset.

## Tests

Tests run real bytecode against the native library. Assert Ethereum semantics (Yellow Paper, EIPs), not current behavior. A test that fails because of an EVM bug stays red; never `it.todo`, `it.skip`, or weaken it. Derive bytecode opcode by opcode and check stack order (first pop = top).
