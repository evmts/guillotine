# EVM orchestration helpers

`state_dump.zig` owns post-state snapshot construction and teardown. Its generic
support type receives EVM, account and EIP dependencies from `src/evm.zig`;
the public `Evm.StateDump` and `Evm.dumpState` entry points remain there.

The caller owns each returned dump and releases it with the same allocator.
Errors unwind address strings, code copies and storage maps before ownership
transfers into the snapshot. No instruction-execution hot path lives here.

Regression coverage: `zig build test-integration -Dtest-filter=W3-3` covers
delegation designators, empty code, fee recipients and allocation failures;
`zig build test-opcodes` covers disabled tracking and accumulated touched state.
