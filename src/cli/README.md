# Guillotine CLI

Native incur-style CLI and newline-delimited stdio MCP server. See the
[CLI and MCP guide](../../docs/src/pages/guides/cli-and-mcp.mdx) for usage.

- `commands.zig` declares the shared command registry; `framework.zig` validates
  inputs and invokes handlers for both argv and MCP callers.
- `root.zig` wires streams, parsing, output selection and exit codes.
- `exec.zig`, `cmd_exec.zig`, `cmd_diff.zig`, and `cmd_info.zig` implement execution,
  tracing, differential checks, chain metadata, disassembly and benchmarking.
- `format.zig` and `format_text.zig` render TOON, JSON, YAML, Markdown and JSONL.
- `manifest.zig`, `builtins.zig` and `completions.zig` generate help, schemas,
  skills, client registration and shell completions from the registry.
- `mcp.zig` serves tools in-process with a fresh arena for each request.

Run `zig build test-cli` from the repository root. The same tests are included in
`zig build test-unit`. Ownership of production allocations is tracked in
[`MEMORY.md`](../../MEMORY.md).
