# Foundry Solidity compiler bindings

Use this package to compile a Solidity file or an in-memory source. The
[Rust wrapper](src/lib.rs) calls Foundry, the [C header](foundry_wrapper.h)
defines the native boundary, and the [Zig adapter](compiler.zig) copies
the results into caller-owned memory.

## Check the native wrapper

Start at the repository root. You need a Rust toolchain with Cargo, a C
toolchain and access to the Solidity compiler version required by the source.
The first run can download dependencies and a compiler. The
[Cargo workspace](../../Cargo.toml) names this package `foundry_wrapper`.
Its [build script](build.rs) generates `foundry_wrapper.h` using the
`cbindgen` build dependency.

Follow the [repository build rules](../../AGENTS.md) and run the host
admission check first. Continue with Cargo only on an admitted host.

```sh
bash scripts/factory-host-guard.sh admit --kind build --json
```

```sh
cargo test --locked -p foundry_wrapper
```

Look for `test_compile_simple_contract`. It passes Solidity source through
the C interface, checks the result and frees it. The suite also checks
settings, invalid inputs and diagnostic cleanup. Compare the generated
header with the checked-in one if you change the Rust interface.

## Read the Zig adapter

**Zig 0.17.1 compatibility.** The [repository manifest](../../build.zig.zon)
requires at least Zig 0.17.1. The native adapter still calls
`allocator.dupeZ`. A direct build of the compiler settings test stops there
because that method is unavailable in 0.17.1. Passing the Rust tests does
not establish that the Zig adapter builds. The following is an API reference
for the current source.

[Module setup](../../src/modules.build.zig) translates the header as
`foundry_wrapper_c` and adds the Zig package as `compilers`.
[package.zig](package.zig) exposes `Compilers.Compiler` and `CompilerSettings`.
The separate [WebAssembly adapter](compiler_wasm.zig) has its own interface.

| Native operation | Arguments in order | Result |
| --- | --- | --- |
| `Compiler.compile_file` | Allocator, Solidity file path, settings | Compilation result |
| `Compiler.compile_source` | Allocator, source name such as `Counter.sol`, Solidity source text, settings | Compilation result |
| `Compiler.install_solc_version` | Allocator, version string | Installs a missing compiler or finds the existing one |
| `Compiler.clear_cache` | Optional directory path | Removes the cache directory recursively |

For cache cleanup, pass a directory reserved for disposable compiler data.
A null path selects `.cache` relative to the process working directory.
Check the path before using this operation.

### Configure the compiler

`CompilerSettings{}` enables the optimizer with 200 runs, enables caching,
and requests the ABI, creation bytecode and deployed bytecode. It leaves the
EVM version and cache path unset and supplies no import remappings.

| Fields | Use |
| --- | --- |
| `optimizer_enabled`, `optimizer_runs` | Control optimization and the expected run count. |
| `evm_version` | Select a target such as `paris`. |
| `remappings` | Map Solidity import prefixes to source paths. |
| `cache_enabled`, `cache_path` | Configure the compilation cache. |
| `output_abi`, `output_bytecode`, `output_deployed_bytecode` | Select the corresponding contract outputs. |
| `output_ast` | Request AST output from the compiler. The Zig result has no AST field. |

### Handle results and diagnostics

The two compile calls return error unions. Handle a failed call before
reading a result. After a successful call, bind the result to a mutable
variable and use `defer result.deinit()`. The result owns its contract and
diagnostic slices. Copy any bytes you need to keep beyond that lifetime.

1. Check `result.errors` and `result.warnings`. A diagnostic carries severity,
   an error code, a message and an optional source location.
2. Find the contract by `name` in `result.contracts`. A source may define more
   than one contract.
3. Read `contract.abi` as JSON text in a `[]const u8`. Handle an empty slice
   before parsing. Its length counts bytes. To count entries, decode the JSON
   array first.
4. Read `bytecode` for creation or `deployed_bytecode` for runtime code.
   Available bytecode is returned as `0x`-prefixed text. Unlinked library
   references may still be present. Missing output is an empty slice.

See the `compile simple contract` and `convert_c_result handles empty ABI and
structured diagnostics` tests in [compiler.zig](compiler.zig) for examples of
the expected data and ownership.

## License

See the [repository license](../../LICENSE).
